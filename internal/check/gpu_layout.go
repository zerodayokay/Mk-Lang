// Why: types crossing GPU memory boundaries (Uniform, Storage, Immediate,
// Workgroup, Vertex, BytesOf, SliceBytes, VertexLayoutOf) must agree byte-for-
// byte across CPU, SPIR-V (std140/std430), and HLSL (cbuffer/StructuredBuffer).
//
// What: layout and zero-padding verifiers (checkUniformLayout,
// checkImmediateLayout, checkStorageLayout, checkNoPadding, checkVertexLayout,
// checkWorkgroupType, checkVaryingType, checkFragmentOutputType) and shared
// std.gpu type classifiers.
//
// How: walks closed types recursively using Checker.Layout for CPU offsets and
// checks exact equality against SPIR-V and HLSL rules, emitting actionable
// E1302 diagnostics naming the offending field and offset.

package check

import (
	"fmt"

	"mk/internal/diag"
	"mk/internal/source"
	"mk/internal/types"
)

// gpuModPath is the module path of std.gpu.
const gpuModPath = "std.gpu"

// gpuTypeName returns the top-level item name when t is a KNamed type defined
// in std.gpu, or ("", nil, false).
func (c *Checker) gpuTypeName(t types.TypeID) (string, []types.GenericArg, bool) {
	if t == types.NoType || t == types.Poison {
		return "", nil, false
	}
	ty := c.cfg.Types.Get(t)
	if ty.Kind != types.KNamed || ty.Item == types.NoItem {
		return "", nil, false
	}
	it := c.cfg.Items.Get(ty.Item)
	if it == nil || it.Owner != types.NoItem {
		return "", nil, false
	}
	m := c.cfg.Items.Module(it.Module)
	if m == nil || m.Path != gpuModPath {
		return "", nil, false
	}
	return c.cfg.Interner.Str(it.Name), ty.Args, true
}

// gpuScalarInfo classifies a GPU scalar/vector/matrix leaf type.
type gpuLeafInfo struct {
	ok          bool
	isVec       bool
	isMat       bool
	isF16       bool
	isInt       bool
	isBool      bool
	lanes       int
	rows        int
	cols        int
	elemBytes   uint64
	std140Align uint64
	std140Size  uint64
	std430Align uint64
	std430Size  uint64
	hlslAlign   uint64 // StructuredBuffer scalar alignment
	hlslSize    uint64
}

func (c *Checker) gpuLeaf(t types.TypeID) gpuLeafInfo {
	ty := c.cfg.Types.Get(t)
	switch ty.Kind {
	case types.KFloat:
		if ty.Bits == 32 {
			return gpuLeafInfo{ok: true, elemBytes: 4, std140Align: 4, std140Size: 4, std430Align: 4, std430Size: 4, hlslAlign: 4, hlslSize: 4}
		}
		return gpuLeafInfo{}
	case types.KInt:
		if ty.Bits == 32 {
			return gpuLeafInfo{ok: true, isInt: true, elemBytes: 4, std140Align: 4, std140Size: 4, std430Align: 4, std430Size: 4, hlslAlign: 4, hlslSize: 4}
		}
		return gpuLeafInfo{}
	case types.KBool:
		return gpuLeafInfo{ok: true, isBool: true, elemBytes: 1}
	}
	name, _, ok := c.gpuTypeName(t)
	if !ok {
		return gpuLeafInfo{}
	}
	switch name {
	case "F16":
		return gpuLeafInfo{ok: true, isF16: true, elemBytes: 2, std140Align: 2, std140Size: 2, std430Align: 2, std430Size: 2, hlslAlign: 2, hlslSize: 2}
	case "Vec2f":
		return gpuLeafInfo{ok: true, isVec: true, lanes: 2, elemBytes: 4, std140Align: 8, std140Size: 8, std430Align: 8, std430Size: 8, hlslAlign: 4, hlslSize: 8}
	case "Vec3f":
		return gpuLeafInfo{ok: true, isVec: true, lanes: 3, elemBytes: 4, std140Align: 16, std140Size: 12, std430Align: 16, std430Size: 12, hlslAlign: 4, hlslSize: 12}
	case "Vec4f":
		return gpuLeafInfo{ok: true, isVec: true, lanes: 4, elemBytes: 4, std140Align: 16, std140Size: 16, std430Align: 16, std430Size: 16, hlslAlign: 4, hlslSize: 16}
	case "Vec2i", "Vec2u":
		return gpuLeafInfo{ok: true, isVec: true, isInt: true, lanes: 2, elemBytes: 4, std140Align: 8, std140Size: 8, std430Align: 8, std430Size: 8, hlslAlign: 4, hlslSize: 8}
	case "Vec3i", "Vec3u":
		return gpuLeafInfo{ok: true, isVec: true, isInt: true, lanes: 3, elemBytes: 4, std140Align: 16, std140Size: 12, std430Align: 16, std430Size: 12, hlslAlign: 4, hlslSize: 12}
	case "Vec4i", "Vec4u":
		return gpuLeafInfo{ok: true, isVec: true, isInt: true, lanes: 4, elemBytes: 4, std140Align: 16, std140Size: 16, std430Align: 16, std430Size: 16, hlslAlign: 4, hlslSize: 16}
	case "Vec2h":
		return gpuLeafInfo{ok: true, isVec: true, isF16: true, lanes: 2, elemBytes: 2, std140Align: 4, std140Size: 4, std430Align: 4, std430Size: 4, hlslAlign: 2, hlslSize: 4}
	case "Vec3h":
		return gpuLeafInfo{ok: true, isVec: true, isF16: true, lanes: 3, elemBytes: 2, std140Align: 8, std140Size: 6, std430Align: 8, std430Size: 6, hlslAlign: 2, hlslSize: 6}
	case "Vec4h":
		return gpuLeafInfo{ok: true, isVec: true, isF16: true, lanes: 4, elemBytes: 2, std140Align: 8, std140Size: 8, std430Align: 8, std430Size: 8, hlslAlign: 2, hlslSize: 8}
	case "Vec2b":
		return gpuLeafInfo{ok: true, isVec: true, isBool: true, lanes: 2, elemBytes: 1}
	case "Vec3b":
		return gpuLeafInfo{ok: true, isVec: true, isBool: true, lanes: 3, elemBytes: 1}
	case "Vec4b":
		return gpuLeafInfo{ok: true, isVec: true, isBool: true, lanes: 4, elemBytes: 1}
	case "Mat2f":
		return gpuLeafInfo{ok: true, isMat: true, rows: 2, cols: 2, elemBytes: 4, std140Align: 16, std140Size: 32, std430Align: 8, std430Size: 16, hlslAlign: 4, hlslSize: 16}
	case "Mat3f":
		return gpuLeafInfo{ok: true, isMat: true, rows: 3, cols: 3, elemBytes: 4, std140Align: 16, std140Size: 48, std430Align: 16, std430Size: 48, hlslAlign: 4, hlslSize: 36}
	case "Mat3x4f":
		return gpuLeafInfo{ok: true, isMat: true, rows: 3, cols: 4, elemBytes: 4, std140Align: 16, std140Size: 48, std430Align: 16, std430Size: 48, hlslAlign: 4, hlslSize: 48}
	case "Mat4f":
		return gpuLeafInfo{ok: true, isMat: true, rows: 4, cols: 4, elemBytes: 4, std140Align: 16, std140Size: 64, std430Align: 16, std430Size: 64, hlslAlign: 4, hlslSize: 64}
	}
	return gpuLeafInfo{}
}

// gpuAlignUp rounds n up to a multiple of a.
func gpuAlignUp(n, a uint64) uint64 {
	if a <= 1 {
		return n
	}
	return (n + a - 1) / a * a
}

// gpuConstInt evaluates a ConstArg that is either CAValue or a closed CASizeOf.
func (c *Checker) gpuConstInt(a types.ConstArg) (int64, bool) {
	switch a.Kind {
	case types.CAValue:
		return c.constInt(a.Value)
	case types.CASizeOf:
		if a.Type != types.NoType && a.Type != types.Poison && c.closed(a.Type) && !c.sizeOnCycle(a.Type) {
			return int64(c.Layout(a.Type).Shape.Size), true
		}
	}
	return 0, false
}

// isGPUCompactVertexType reports whether t is one of std.gpu's vertex-only
// packed attribute types (Unorm8x2..Float16x4) that hardware vertex fetch
// unpacks to Vec2/4f/i/u and cannot be placed in buffers or workgroup memory.
func (c *Checker) isGPUCompactVertexType(t types.TypeID) bool {
	name, _, ok := c.gpuTypeName(t)
	if !ok {
		return false
	}
	switch name {
	case "Unorm8x2", "Unorm8x4", "Snorm8x2", "Snorm8x4",
		"Uint8x2", "Uint8x4", "Sint8x2", "Sint8x4",
		"Unorm16x2", "Unorm16x4", "Snorm16x2", "Snorm16x4",
		"Float16x2", "Float16x4":
		return true
	}
	return false
}

// isGPUOpaqueHandle reports whether t is a sealed std.gpu handle/context type
// that must never be forged via SliceBytesMut.
func (c *Checker) isGPUOpaqueHandle(t types.TypeID) bool {
	name, _, ok := c.gpuTypeName(t)
	if !ok {
		return false
	}
	switch name {
	case "CompiledShader", "ComputeCtx", "FragmentCtx", "VertexCtx", "WaveCtx", "IeeeFloatCtx",
		"Uniform", "DynamicUniform", "Storage", "StorageMut", "Immediate", "Workgroup",
		"AccelStruct", "RayQuery",
		"SamplerBind", "CompareSamplerBind",
		"Texture2D", "Texture2DArray", "Texture3D", "TextureCube", "TextureCubeArray", "Texture2DMS",
		"DepthTexture2D", "DepthTexture2DArray", "DepthTextureCube",
		"StorageTex2D", "StorageTex2DMut", "StorageTex2DArray", "StorageTex2DArrayMut",
		"StorageTex3D", "StorageTex3DMut",
		"FmtRgba8Unorm", "FmtRgba16Float", "FmtRgba32Float", "FmtR32Float", "FmtR32Uint", "FmtR32Sint",
		"FmtRg32Float", "FmtRg32Uint", "FmtRgba32Uint", "FmtRgba32Sint":
		return true
	}
	return false
}

// gpuLayoutMode selects which buffer layout contract is being verified.
type gpuLayoutMode uint8

const (
	gpuLayoutUniform gpuLayoutMode = iota
	gpuLayoutDynamicUniform
	gpuLayoutImmediate
	gpuLayoutStorage
)

// checkGPUBufferType verifies that closed type t has an exact matching layout
// across CPU, SPIR-V, and HLSL under mode. Reports E1302 on any mismatch.
func (c *Checker) checkGPUBufferType(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID, mode gpuLayoutMode, label string) bool {
	if t == types.NoType || t == types.Poison || !c.closed(t) {
		return true
	}
	if c.sizeOnCycle(t) {
		return false
	}
	cpuLay := c.Layout(t)
	if cpuLay.Shape.Size == 0 {
		*sink = append(*sink, diag.New(diag.E1302, at, label+" type `"+c.cfg.Types.TypeString(t, nil)+"` is zero-sized"))
		return false
	}
	switch mode {
	case gpuLayoutImmediate:
		if cpuLay.Shape.Size > 128 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`Immediate` type `%s` is %d bytes, exceeding the 128-byte push-constant limit", c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size)))
			return false
		}
		if cpuLay.Shape.Size%4 != 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`Immediate` type `%s` is %d bytes, which must be a multiple of 4 bytes", c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size)))
			return false
		}
	case gpuLayoutUniform:
		if cpuLay.Shape.Size > 65536 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`Uniform` type `%s` is %d bytes, exceeding the 65536-byte uniform buffer limit", c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size)))
			return false
		}
	case gpuLayoutDynamicUniform:
		if cpuLay.Shape.Size > 65536 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`DynamicUniform` type `%s` is %d bytes, exceeding the 65536-byte uniform buffer limit", c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size)))
			return false
		}
		if cpuLay.Shape.Size%16 != 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`DynamicUniform` type `%s` is %d bytes, which must be a multiple of 16 bytes", c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size)))
			return false
		}
	case gpuLayoutStorage:
		if cpuLay.Shape.Size%4 != 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("%s element `%s` has stride %d bytes, which must be a multiple of 4 bytes (use `Vec2h`/`Vec4h` or explicit padding)", label, c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size)))
			return false
		}
	}
	baseMode := mode
	if baseMode == gpuLayoutDynamicUniform {
		baseMode = gpuLayoutUniform
	}
	spvSize, _, ok := c.checkGPUBufferRec(sink, at, t, baseMode, 0, label)
	if !ok {
		return false
	}
	if spvSize != cpuLay.Shape.Size {
		*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("%s type `%s` has CPU size %d bytes but GPU size %d bytes; add explicit padding fields so CPU, SPIR-V, and HLSL sizes match", label, c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size, spvSize)))
		return false
	}
	if okPad, why := c.hasZeroPadding(t); !okPad {
		*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("%s type `%s` (%d bytes) has implicit padding (%s); add explicit padding fields", label, c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size, why)))
		return false
	}
	return true
}

// checkGPUBufferRec returns (gpuSize, gpuAlign, ok) while verifying every field's
// offset matches CPU, SPIR-V, and HLSL.
func (c *Checker) checkGPUBufferRec(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID, mode gpuLayoutMode, depth int, label string) (uint64, uint64, bool) {
	if depth > 32 {
		*sink = append(*sink, diag.New(diag.E1302, at, label+" type nesting exceeds limit"))
		return 0, 0, false
	}
	if c.isGPUCompactVertexType(t) {
		*sink = append(*sink, diag.New(diag.E1302, at, label+" cannot hold vertex-only packed type `"+c.cfg.Types.TypeString(t, nil)+"` (only allowed inside `gpu.Attr[Loc, T]`)"))
		return 0, 0, false
	}
	leaf := c.gpuLeaf(t)
	if leaf.ok {
		if leaf.isBool {
			*sink = append(*sink, diag.New(diag.E1302, at, label+" cannot hold `bool` (use `u32` instead, since GPU host buffers do not share bool representation)"))
			return 0, 0, false
		}
		if mode == gpuLayoutImmediate && leaf.isF16 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`Immediate` push constants cannot hold 16-bit float `%s` (use `f32` or packed `u32` via `F32ToF16Bits`)", c.cfg.Types.TypeString(t, nil))))
			return 0, 0, false
		}
		if (mode == gpuLayoutUniform || mode == gpuLayoutImmediate) && leaf.isMat && (leaf.rows == 2 || (leaf.rows == 3 && leaf.cols == 3)) {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("%s cannot hold `%s` directly (std140 pads matrix rows to 16 bytes); use `Mat4f` or explicit `Vec4f` rows", label, c.cfg.Types.TypeString(t, nil))))
			return 0, 0, false
		}
		if mode == gpuLayoutStorage && leaf.isMat && leaf.rows == 3 && leaf.cols == 3 {
			// Mat3f in Storage is lowered to 3 rows of 3 scalars (36 bytes) matching CPU & HLSL.
			return 36, 4, true
		}
		if mode == gpuLayoutUniform || mode == gpuLayoutImmediate {
			return leaf.std140Size, leaf.std140Align, true
		}
		// Storage uses scalar alignment matching CPU, HLSL StructuredBuffer, and
		// Vulkan 1.2 scalarBlockLayout (enabled automatically by std.gpu).
		return leaf.hlslSize, leaf.hlslAlign, true
	}
	ty := c.cfg.Types.Get(t)
	switch ty.Kind {
	case types.KArray:
		if mode == gpuLayoutImmediate {
			*sink = append(*sink, diag.New(diag.E1302, at, "`Immediate` push constants cannot contain arrays (std.gpu SPIR-V validator requires scalar, vector, or Mat4f members)"))
			return 0, 0, false
		}
		n, ok := c.gpuConstInt(ty.Len)
		if !ok {
			if ty.Len.Kind == types.CAParam {
				return 0, 0, true
			}
			*sink = append(*sink, diag.New(diag.E1302, at, label+" array length must be a positive compile-time constant"))
			return 0, 0, false
		}
		if n <= 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, label+" array length must be positive"))
			return 0, 0, false
		}
		esize, ealign, ok := c.checkGPUBufferRec(sink, at, ty.Elem, mode, depth+1, label)
		if !ok {
			return 0, 0, false
		}
		if esize == 0 {
			return 0, 1, true
		}
		cpuElem := c.Layout(ty.Elem).Shape.Size
		stride := gpuAlignUp(esize, ealign)
		if mode == gpuLayoutUniform {
			stride = gpuAlignUp(stride, 16)
			ealign = max(ealign, 16)
		}
		if stride != cpuElem {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("%s array element `%s` has CPU stride %d bytes but GPU stride %d bytes (std140 arrays require 16-byte stride)", label, c.cfg.Types.TypeString(ty.Elem, nil), cpuElem, stride)))
			return 0, 0, false
		}
		return uint64(n) * stride, ealign, true

	case types.KNamed:
		if inner, enabled, known := c.unwrapGPUWhen(t); known {
			if !enabled {
				return 0, 1, true
			}
			if inner != t {
				return c.checkGPUBufferRec(sink, at, inner, mode, depth, label)
			}
		}
		it := c.cfg.Items.Get(ty.Item)
		sd, ok := c.declOfItem(it).(*types.StructDecl)
		if !ok {
			*sink = append(*sink, diag.New(diag.E1302, at, label+" cannot hold non-struct type `"+c.cfg.Types.TypeString(t, nil)+"`"))
			return 0, 0, false
		}
		if mode == gpuLayoutImmediate && depth > 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, "`Immediate` push constants cannot contain nested structs (std.gpu requires flat scalar, vector, or Mat4f fields)"))
			return 0, 0, false
		}
		if sd.Packed != 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, label+" cannot hold `packed` struct `"+c.cfg.Types.TypeString(t, nil)+"`"))
			return 0, 0, false
		}
		cpuLay := c.Layout(t)
		var spvOff uint64
		var hlslOff uint64
		var maxAlign uint64 = 1
		if mode == gpuLayoutUniform && depth > 0 {
			maxAlign = 16
		}
		liveFields := 0
		for i, f := range sd.Fields {
			ft := c.subst(f.Type, ty.Args, types.NoType)
			fname := c.cfg.Interner.Str(f.Name)
			unwrapped, enabled, known := c.unwrapGPUWhen(ft)
			if known && !enabled {
				continue
			}
			if known {
				ft = unwrapped
			}
			if mode == gpuLayoutImmediate {
				fl := c.gpuLeaf(ft)
				if !fl.ok || fl.isBool || fl.isF16 || (fl.isMat && !(fl.rows == 4 && fl.cols == 4)) {
					*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`Immediate` field `%s` of type `%s` is not allowed (push constants support f32, i32, u32, Vec2..4, and Mat4f)", fname, c.cfg.Types.TypeString(ft, nil))))
					return 0, 0, false
				}
			}
			fsize, falign, ok := c.checkGPUBufferRec(sink, at, ft, mode, depth+1, label)
			if !ok {
				return 0, 0, false
			}
			if fsize == 0 {
				continue
			}
			liveFields++
			if mode == gpuLayoutUniform || mode == gpuLayoutImmediate {
				// HLSL cbuffer rule: a field cannot straddle a 16-byte register boundary
				// unless it starts on a 16-byte boundary.
				spvOff = gpuAlignUp(spvOff, falign)
				hlslOff = gpuAlignUp(hlslOff, falign)
				if fsize <= 16 && (hlslOff/16) != ((hlslOff+fsize-1)/16) {
					hlslOff = gpuAlignUp(hlslOff, 16)
				}
			} else {
				// Storage: check both std430 and HLSL StructuredBuffer offsets!
				spvOff = gpuAlignUp(spvOff, falign)
				hAlign := c.hlslStorageAlign(ft)
				hlslOff = gpuAlignUp(hlslOff, hAlign)
			}
			cpuOff := cpuLay.Fields[i].Offset
			if cpuOff != spvOff || cpuOff != hlslOff {
				hint := "add explicit padding fields or reorder fields from largest to smallest alignment"
				if leafF := c.gpuLeaf(ft); leafF.isVec && leafF.lanes == 3 {
					hint = "a `Vec3f` has 16-byte std430/std140 alignment on Vulkan but 4-byte alignment on CPU/HLSL; align it to a 16-byte offset or store three scalar `f32` fields (`x, y, z`) as packed scalar records"
				}
				*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("%s struct `%s` field `%s` has CPU offset %d, SPIR-V offset %d, HLSL offset %d; %s", label, c.cfg.Types.TypeString(t, nil), fname, cpuOff, spvOff, hlslOff, hint)))
				return 0, 0, false
			}
			spvOff += fsize
			hlslOff += fsize
			if falign > maxAlign {
				maxAlign = falign
			}
		}
		if liveFields == 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, label+" struct `"+c.cfg.Types.TypeString(t, nil)+"` has no live fields"))
			return 0, 0, false
		}
		if mode == gpuLayoutUniform && depth > 0 {
			spvOff = gpuAlignUp(spvOff, 16)
			maxAlign = gpuAlignUp(maxAlign, 16)
		} else {
			spvOff = gpuAlignUp(spvOff, maxAlign)
		}
		if mode == gpuLayoutStorage {
			// Also check HLSL struct trailing stride agreement!
			hlslStride := gpuAlignUp(hlslOff, c.hlslStorageAlign(t))
			if hlslStride != spvOff || spvOff != cpuLay.Shape.Size {
				*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("%s struct `%s` has CPU size %d, SPIR-V stride %d, HLSL stride %d; add explicit trailing padding or use scalar fields", label, c.cfg.Types.TypeString(t, nil), cpuLay.Shape.Size, spvOff, hlslStride)))
				return 0, 0, false
			}
		}
		return spvOff, maxAlign, true
	}
	*sink = append(*sink, diag.New(diag.E1302, at, label+" cannot hold type `"+c.cfg.Types.TypeString(t, nil)+"`"))
	return 0, 0, false
}

// hlslStorageAlign returns the HLSL StructuredBuffer<T> alignment of t
// (scalar alignment: 4 for 32-bit types, 2 for 16-bit types).
func (c *Checker) hlslStorageAlign(t types.TypeID) uint64 {
	if leaf := c.gpuLeaf(t); leaf.ok {
		if leaf.hlslAlign > 0 {
			return leaf.hlslAlign
		}
		return 4
	}
	ty := c.cfg.Types.Get(t)
	switch ty.Kind {
	case types.KArray:
		return c.hlslStorageAlign(ty.Elem)
	case types.KNamed:
		if inner, enabled, known := c.unwrapGPUWhen(t); known {
			if !enabled {
				return 1
			}
			if inner != t {
				return c.hlslStorageAlign(inner)
			}
		}
		it := c.cfg.Items.Get(ty.Item)
		if sd, ok := c.declOfItem(it).(*types.StructDecl); ok {
			var maxA uint64 = 1
			for _, f := range sd.Fields {
				ft := c.subst(f.Type, ty.Args, types.NoType)
				unwrapped, enabled, known := c.unwrapGPUWhen(ft)
				if known && !enabled {
					continue
				}
				if known {
					ft = unwrapped
				}
				a := c.hlslStorageAlign(ft)
				if a > maxA {
					maxA = a
				}
			}
			return maxA
		}
	}
	return 4
}

// checkGPUByteView verifies that closed type t is safe to view as raw bytes
// for gpu.BytesOf, gpu.SliceBytes, and gpu.SliceBytesMut.
// Unlike checkNoPadding, this delegates to Checker.byteViewArg (rejecting
// references, slices, str, raw pointers, fn values, enums, optionals, !Freeze
// atomics, opaque structs, and implicit padding while recording incremental
// check reads), and additionally restricts SliceBytesMut against bool, char,
// sealed std.gpu handles, and cross-module unexported fields.
func (c *Checker) checkGPUByteView(env *Env, sink *[]*diag.Diagnostic, at source.Span, t types.TypeID, fnName string, callerMod types.ModuleID, rec recorder) bool {
	if t == types.NoType || t == types.Poison || !c.closed(t) {
		return true
	}
	if c.sizeOnCycle(t) {
		*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`gpu.%s` cannot view recursive type `%s` as raw bytes", fnName, c.cfg.Types.TypeString(t, nil))))
		return false
	}
	ok, why := c.byteViewArg(env, t, rec, map[types.TypeID]bool{})
	if !ok {
		lay := c.Layout(t)
		*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`gpu.%s` requires `%s` (%d bytes) to be unpadded plain bytes without references, pointers, enums, or fn values (%s)", fnName, c.cfg.Types.TypeString(t, nil), lay.Shape.Size, why)))
		return false
	}
	if fnName == "SliceBytesMut" {
		if okMut, whyMut := c.gpuMutByteSafe(t, callerMod, map[types.TypeID]bool{}); !okMut {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`gpu.SliceBytesMut` cannot mutably alias `%s` as raw bytes: %s", c.cfg.Types.TypeString(t, nil), whyMut)))
			return false
		}
	}
	return true
}

func (c *Checker) gpuMutByteSafe(t types.TypeID, callerMod types.ModuleID, seen map[types.TypeID]bool) (bool, string) {
	if t == types.NoType || t == types.Poison || seen[t] {
		return true, ""
	}
	seen[t] = true
	if c.isGPUOpaqueHandle(t) {
		return false, "cannot mutably overwrite sealed `std.gpu` handle/context `" + c.cfg.Types.TypeString(t, nil) + "`"
	}
	ty := c.cfg.Types.Get(t)
	switch ty.Kind {
	case types.KBool:
		return false, "`bool` has restricted bit patterns (0 or 1); use `u32` or `u8` for mutable GPU readback"
	case types.KChar:
		return false, "`char` must hold valid Unicode scalar values; use `u32` for mutable GPU readback"
	case types.KArray:
		return c.gpuMutByteSafe(ty.Elem, callerMod, seen)
	case types.KRecord:
		for _, f := range ty.Fields {
			if ok, why := c.gpuMutByteSafe(f.Type, callerMod, seen); !ok {
				return false, why
			}
		}
	case types.KNamed:
		if elem, enabled, known, ok := c.gpuWhen(t); ok && known {
			if !enabled {
				return true, ""
			}
			return c.gpuMutByteSafe(elem, callerMod, seen)
		}
		it := c.cfg.Items.Get(ty.Item)
		if sd, ok := c.declOfItem(it).(*types.StructDecl); ok {
			checkExp := callerMod != types.NoModule && it.Module != callerMod
			from := accessFrom{module: callerMod}
			for _, f := range sd.Fields {
				if checkExp && c.canSeeField(from, it, f) != accessAllowed {
					return false, fmt.Sprintf("struct `%s` has non-exported field `%s` from another module", c.cfg.Types.TypeString(t, nil), c.cfg.Interner.Str(f.Name))
				}
				ft := c.subst(f.Type, ty.Args, types.NoType)
				if ok, why := c.gpuMutByteSafe(ft, callerMod, seen); !ok {
					return false, why
				}
			}
		}
	}
	return true, ""
}

// checkWorkgroupType verifies that closed type T in `mut gpu.Workgroup[T]`
// holds only valid, non-empty GPU types (no 64-bit scalars, pointers, str,
// slices, fn values, zero-sized structs, [0]T arrays, or vertex-only types).
func (c *Checker) checkWorkgroupType(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID) bool {
	if t == types.NoType || t == types.Poison || !c.closed(t) || c.sizeOnCycle(t) {
		return true
	}
	if reason := c.gpuForbiddenType(t, false); reason != "" {
		*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("`gpu.Workgroup` cannot hold `%s`: %s", c.cfg.Types.TypeString(t, nil), reason)))
		return false
	}
	if c.Layout(t).Shape.Size == 0 {
		*sink = append(*sink, diag.New(diag.E1302, at, "`gpu.Workgroup` cannot hold zero-sized type `"+c.cfg.Types.TypeString(t, nil)+"`"))
		return false
	}
	return c.checkWorkgroupRec(sink, at, t, 0)
}

func (c *Checker) checkWorkgroupRec(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID, depth int) bool {
	if depth > 32 {
		*sink = append(*sink, diag.New(diag.E1302, at, "`gpu.Workgroup` type nesting exceeds limit"))
		return false
	}
	if c.isGPUCompactVertexType(t) {
		*sink = append(*sink, diag.New(diag.E1302, at, "`gpu.Workgroup` cannot hold vertex-only packed type `"+c.cfg.Types.TypeString(t, nil)+"`"))
		return false
	}
	if leaf := c.gpuLeaf(t); leaf.ok {
		return true
	}
	ty := c.cfg.Types.Get(t)
	switch ty.Kind {
	case types.KArray:
		n, ok := c.gpuConstInt(ty.Len)
		if !ok {
			if ty.Len.Kind == types.CAParam {
				return true
			}
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu.Workgroup` array length must be a positive constant"))
			return false
		}
		if n <= 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu.Workgroup` array length must be positive"))
			return false
		}
		return c.checkWorkgroupRec(sink, at, ty.Elem, depth+1)
	case types.KNamed:
		if inner, enabled, known := c.unwrapGPUWhen(t); known {
			if !enabled {
				return true
			}
			if inner != t {
				return c.checkWorkgroupRec(sink, at, inner, depth)
			}
		}
		it := c.cfg.Items.Get(ty.Item)
		sd, ok := c.declOfItem(it).(*types.StructDecl)
		if !ok || len(sd.Fields) == 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu.Workgroup` cannot hold empty or non-struct type `"+c.cfg.Types.TypeString(t, nil)+"`"))
			return false
		}
		live := 0
		for _, f := range sd.Fields {
			ft := c.subst(f.Type, ty.Args, types.NoType)
			unwrapped, enabled, known := c.unwrapGPUWhen(ft)
			if known && !enabled {
				continue
			}
			if known {
				ft = unwrapped
			}
			if c.Layout(ft).Shape.Size == 0 {
				continue
			}
			live++
			if !c.checkWorkgroupRec(sink, at, ft, depth+1) {
				return false
			}
		}
		if live == 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, "`gpu.Workgroup` cannot hold empty struct `"+c.cfg.Types.TypeString(t, nil)+"`"))
			return false
		}
		return true
	}
	*sink = append(*sink, diag.New(diag.E1302, at, "`gpu.Workgroup` cannot hold type `"+c.cfg.Types.TypeString(t, nil)+"`"))
	return false
}

// checkNoPadding verifies that closed type t contains zero implicit padding
// bytes. Retained as a helper for buffer layout checking.
func (c *Checker) checkNoPadding(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID, fnName string) bool {
	return c.checkGPUByteView(nil, sink, at, t, fnName, types.NoModule, recorder{})
}

func (c *Checker) hasZeroPadding(t types.TypeID) (bool, string) {
	ty := c.cfg.Types.Get(t)
	switch ty.Kind {
	case types.KInt, types.KIntPtr, types.KFloat, types.KBool, types.KChar:
		return true, ""
	case types.KArray:
		return c.hasZeroPadding(ty.Elem)
	case types.KNamed:
		if elem, enabled, known, ok := c.gpuWhen(t); ok && known {
			if !enabled {
				return true, ""
			}
			return c.hasZeroPadding(elem)
		}
		it := c.cfg.Items.Get(ty.Item)
		switch d := c.declOfItem(it).(type) {
		case *types.StructDecl:
			lay := c.Layout(t)
			var sum uint64
			for i, f := range d.Fields {
				ft := c.subst(f.Type, ty.Args, types.NoType)
				if ok, why := c.hasZeroPadding(ft); !ok {
					return false, why
				}
				flay := c.Layout(ft)
				if lay.Fields[i].Offset != sum {
					return false, fmt.Sprintf("padding before field `%s` at offset %d", c.cfg.Interner.Str(f.Name), lay.Fields[i].Offset)
				}
				sum += flay.Shape.Size
			}
			if sum != lay.Shape.Size {
				return false, fmt.Sprintf("%d trailing padding bytes", lay.Shape.Size-sum)
			}
			return true, ""
		case *types.EnumDecl:
			// C-like tag-only enums have no padding.
			for _, v := range d.Variants {
				if len(v.Fields) > 0 {
					return false, "tagged enum with payload may contain padding"
				}
			}
			return true, ""
		}
	case types.KRecord:
		lay := c.Layout(t)
		var sum uint64
		for i, f := range ty.Fields {
			if ok, why := c.hasZeroPadding(f.Type); !ok {
				return false, why
			}
			flay := c.Layout(f.Type)
			if lay.Fields[i].Offset != sum {
				return false, fmt.Sprintf("padding before field `%s`", c.cfg.Interner.Str(f.Name))
			}
			sum += flay.Shape.Size
		}
		if sum != lay.Shape.Size {
			return false, "trailing padding bytes"
		}
		return true, ""
	}
	return false, "unsupported type for raw GPU byte upload"
}

// gpuVertexAttrFormat maps a vertex attribute field inner type T (from Attr[Loc, T])
// to its VertexFormat name (matching std.gpu.VertexFormat) or "" if invalid.
func (c *Checker) gpuVertexAttrFormat(t types.TypeID) string {
	ty := c.cfg.Types.Get(t)
	if ty.Kind == types.KFloat && ty.Bits == 32 {
		return "Float32"
	}
	if ty.Kind == types.KInt && ty.Bits == 32 {
		if ty.Signed {
			return "Sint32"
		}
		return "Uint32"
	}
	name, _, ok := c.gpuTypeName(t)
	if !ok {
		return ""
	}
	switch name {
	case "Vec2f":
		return "Float32x2"
	case "Vec3f":
		return "Float32x3"
	case "Vec4f":
		return "Float32x4"
	case "Vec2u":
		return "Uint32x2"
	case "Vec3u":
		return "Uint32x3"
	case "Vec4u":
		return "Uint32x4"
	case "Vec2i":
		return "Sint32x2"
	case "Vec3i":
		return "Sint32x3"
	case "Vec4i":
		return "Sint32x4"
	case "Uint8x2", "Uint8x4", "Sint8x2", "Sint8x4",
		"Unorm8x2", "Unorm8x4", "Snorm8x2", "Snorm8x4",
		"Uint16x2", "Uint16x4", "Sint16x2", "Sint16x4",
		"Unorm16x2", "Unorm16x4", "Snorm16x2", "Snorm16x4",
		"Float16x2", "Float16x4":
		return name
	}
	return ""
}

// checkVertexStruct verifies V for Vertex[Slot, V], InstanceVertex[Slot, V],
// or VertexLayoutOf[V](step).
func (c *Checker) checkVertexStruct(sink *[]*diag.Diagnostic, at source.Span, vType types.TypeID, usedLocs map[int64]bool) bool {
	if vType == types.NoType || vType == types.Poison || !c.closed(vType) {
		return true
	}
	ty := c.cfg.Types.Get(vType)
	if ty.Kind != types.KNamed {
		*sink = append(*sink, diag.New(diag.E1302, at, "vertex layout type `"+c.cfg.Types.TypeString(vType, nil)+"` must be a struct of `gpu.Attr[Loc, T]` fields"))
		return false
	}
	sd, ok := c.declOfItem(c.cfg.Items.Get(ty.Item)).(*types.StructDecl)
	if !ok || len(sd.Fields) == 0 {
		*sink = append(*sink, diag.New(diag.E1302, at, "vertex layout type `"+c.cfg.Types.TypeString(vType, nil)+"` must be a non-empty struct"))
		return false
	}
	lay := c.Layout(vType)
	if lay.Shape.Size%4 != 0 {
		*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("vertex struct `%s` stride %d must be a multiple of 4 bytes", c.cfg.Types.TypeString(vType, nil), lay.Shape.Size)))
		return false
	}
	okAll := true
	attrCount := 0
	for i, f := range sd.Fields {
		ft := c.subst(f.Type, ty.Args, types.NoType)
		fname := c.cfg.Interner.Str(f.Name)
		unwrapped, enabled, known := c.unwrapGPUWhen(ft)
		if known && !enabled {
			continue
		}
		if known {
			ft = unwrapped
		}
		aname, aargs, isGPU := c.gpuTypeName(ft)
		if !isGPU || aname != "Attr" {
			// Allow explicit plain unpadded padding fields (e.g. `_pad: u16` or `[2]u8`)
			// so 2-byte vertex formats like Unorm8x2 can pad cleanly to a 4-byte stride.
			if okPad, _ := c.hasZeroPadding(ft); okPad {
				fLeaf := c.cfg.Types.Get(ft)
				if fLeaf.Kind == types.KInt || fLeaf.Kind == types.KArray {
					continue
				}
			}
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("vertex field `%s` must have type `gpu.Attr[Loc, T]` (or an explicit integer/array padding field)", fname)))
			okAll = false
			continue
		}
		if len(aargs) != 2 || !aargs[0].IsConst || aargs[1].IsConst {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("vertex field `%s` must have type `gpu.Attr[Loc, T]`", fname)))
			okAll = false
			continue
		}
		attrCount++
		if loc, ok := c.gpuConstInt(aargs[0].Const); ok {
			if loc < 0 || loc > 15 {
				*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("vertex attribute `%s` location %d must be in 0..15", fname, loc)))
				okAll = false
			} else if usedLocs != nil {
				if usedLocs[loc] {
					*sink = append(*sink, diag.New(diag.E1303, at, fmt.Sprintf("duplicate vertex attribute location %d on field `%s`", loc, fname)))
					okAll = false
				}
				usedLocs[loc] = true
			}
		} else if aargs[0].Const.Kind != types.CAParam {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("vertex attribute `%s` location must be a compile-time constant in 0..15", fname)))
			okAll = false
		}
		if lay.Fields[i].Offset%4 != 0 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("vertex attribute `%s` offset %d must be a multiple of 4 bytes", fname, lay.Fields[i].Offset)))
			okAll = false
		}
		if c.gpuVertexAttrFormat(aargs[1].Type) == "" {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("vertex attribute `%s` has unsupported format type `%s`", fname, c.cfg.Types.TypeString(aargs[1].Type, nil))))
			okAll = false
		}
	}
	if attrCount == 0 && okAll {
		*sink = append(*sink, diag.New(diag.E1302, at, "vertex layout struct `"+c.cfg.Types.TypeString(vType, nil)+"` must contain at least one `gpu.Attr[Loc, T]` field"))
		return false
	}
	return okAll
}

// checkVaryingType checks a vertex-to-fragment varying struct (or single varying
// value). Integer varyings must be wrapped in gpu.Flat[T].
func (c *Checker) checkVaryingType(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID) bool {
	if t == types.NoType || t == types.Poison || !c.closed(t) {
		return true
	}
	checkField := func(fname string, ft types.TypeID) bool {
		flat := false
		if name, args, ok := c.gpuTypeName(ft); ok && (name == "Flat" || name == "NoPerspective") && len(args) == 1 && !args[0].IsConst {
			flat = name == "Flat"
			ft = args[0].Type
		}
		leaf := c.gpuLeaf(ft)
		if !leaf.ok || leaf.isMat || leaf.isBool || leaf.isF16 {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("stage varying `%s` of type `%s` must be an f32/i32/u32 scalar or Vec2..4 (16-bit varyings are not portable across Vulkan/D3D12)", fname, c.cfg.Types.TypeString(ft, nil))))
			return false
		}
		if leaf.isInt && !flat {
			*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("integer varying `%s` of type `%s` must be wrapped in `gpu.Flat[%s]` (no hardware interpolation for integers)", fname, c.cfg.Types.TypeString(ft, nil), c.cfg.Types.TypeString(ft, nil))))
			return false
		}
		return true
	}
	if name, _, ok := c.gpuTypeName(t); ok {
		if name == "Flat" || name == "NoPerspective" || c.gpuLeaf(t).ok {
			return checkField("varying", t)
		}
	}
	if c.gpuLeaf(t).ok {
		return checkField("varying", t)
	}
	ty := c.cfg.Types.Get(t)
	if ty.Kind != types.KNamed {
		*sink = append(*sink, diag.New(diag.E1302, at, "stage varying type `"+c.cfg.Types.TypeString(t, nil)+"` must be a struct or GPU scalar/vector"))
		return false
	}
	sd, ok := c.declOfItem(c.cfg.Items.Get(ty.Item)).(*types.StructDecl)
	if !ok || len(sd.Fields) == 0 {
		*sink = append(*sink, diag.New(diag.E1302, at, "stage varying type `"+c.cfg.Types.TypeString(t, nil)+"` must be a non-empty struct"))
		return false
	}
	liveCount := 0
	for _, f := range sd.Fields {
		ft := c.subst(f.Type, ty.Args, types.NoType)
		if _, enabled, known := c.unwrapGPUWhen(ft); known && !enabled {
			continue
		}
		liveCount++
	}
	if liveCount == 0 {
		*sink = append(*sink, diag.New(diag.E1302, at, "stage varying type `"+c.cfg.Types.TypeString(t, nil)+"` must be a non-empty struct"))
		return false
	}
	if liveCount > 16 {
		*sink = append(*sink, diag.New(diag.E1302, at, fmt.Sprintf("stage varying struct `%s` has %d fields (maximum 16 inter-stage locations)", c.cfg.Types.TypeString(t, nil), liveCount)))
		return false
	}
	okAll := true
	for _, f := range sd.Fields {
		ft := c.subst(f.Type, ty.Args, types.NoType)
		unwrapped, enabled, known := c.unwrapGPUWhen(ft)
		if known && !enabled {
			continue
		}
		if known {
			ft = unwrapped
		}
		if !checkField(c.cfg.Interner.Str(f.Name), ft) {
			okAll = false
		}
	}
	return okAll
}

// checkFragmentOutputType checks the return type of a fragment shader:
// void, a single render target scalar/vector (f32/u32/i32/Vec2/Vec4), FragDepth,
// or a struct of up to 8 color targets plus at most one FragDepth field.
func (c *Checker) checkFragmentOutputType(sink *[]*diag.Diagnostic, at source.Span, t types.TypeID) bool {
	if t == types.Void || t == types.NoType || t == types.Poison || !c.closed(t) {
		return true
	}
	isColorTarget := func(ft types.TypeID) bool {
		leaf := c.gpuLeaf(ft)
		return leaf.ok && !leaf.isMat && !leaf.isBool && !leaf.isF16 && leaf.lanes != 3
	}
	if name, _, ok := c.gpuTypeName(t); ok && name == "FragDepth" {
		return true
	}
	if isColorTarget(t) {
		return true
	}
	ty := c.cfg.Types.Get(t)
	if ty.Kind != types.KNamed {
		*sink = append(*sink, diag.New(diag.E1303, at, "fragment shader return type `"+c.cfg.Types.TypeString(t, nil)+"` must be void, a color vector/scalar, `gpu.FragDepth`, or a struct of color targets"))
		return false
	}
	sd, ok := c.declOfItem(c.cfg.Items.Get(ty.Item)).(*types.StructDecl)
	if !ok || len(sd.Fields) == 0 {
		*sink = append(*sink, diag.New(diag.E1303, at, "fragment shader return type `"+c.cfg.Types.TypeString(t, nil)+"` must be a non-empty struct of render targets"))
		return false
	}
	colors, depths := 0, 0
	okAll := true
	for _, f := range sd.Fields {
		ft := c.subst(f.Type, ty.Args, types.NoType)
		fname := c.cfg.Interner.Str(f.Name)
		unwrapped, enabled, known := c.unwrapGPUWhen(ft)
		if known && !enabled {
			continue
		}
		if known {
			ft = unwrapped
		}
		if name, _, ok := c.gpuTypeName(ft); ok && name == "FragDepth" {
			depths++
			if depths > 1 {
				*sink = append(*sink, diag.New(diag.E1303, at, "fragment output struct can contain at most one `gpu.FragDepth` field"))
				okAll = false
			}
			continue
		}
		if !isColorTarget(ft) {
			*sink = append(*sink, diag.New(diag.E1303, at, fmt.Sprintf("fragment output field `%s` has unsupported render target type `%s`", fname, c.cfg.Types.TypeString(ft, nil))))
			okAll = false
			continue
		}
		colors++
	}
	if colors > 8 {
		*sink = append(*sink, diag.New(diag.E1303, at, fmt.Sprintf("fragment shader outputs %d color targets (maximum 8)", colors)))
		okAll = false
	}
	return okAll
}

// gpuStorageTexFmtValid reports whether t is one of std.gpu's Fmt* storage texture format tags.
func (c *Checker) gpuStorageTexFmtValid(t types.TypeID) bool {
	name, _, ok := c.gpuTypeName(t)
	if !ok {
		return false
	}
	switch name {
	case "FmtRgba8Unorm", "FmtRgba8Snorm", "FmtRgba8Uint", "FmtRgba8Sint",
		"FmtRgba16Float", "FmtRgba16Uint", "FmtRgba16Sint",
		"FmtRgba32Float", "FmtRgba32Uint",
		"FmtR32Float", "FmtR32Uint", "FmtR32Sint",
		"FmtRg32Float", "FmtRg32Uint":
		return true
	}
	return false
}
