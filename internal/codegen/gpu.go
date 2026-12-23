// Why: std.gpu's four host-side compiler intrinsics (ShaderOf, BytesOf,
// SliceBytes, VertexLayoutOf) lower compile-time GPU bytecode, reflection
// metadata, vertex attribute tables, and zero-copy byte reinterpretation
// directly into static rodata and inline LLVM instructions.
//
// What: fnGen.gpuCall, static rodata builders for CompiledShader and
// VertexLayout, dynamic enum discriminant lookup, and gpuFacts for PackFacts.
//
// How: resolves ShaderOf's target via presentTarget (identical to dl.Present),
// lays out every struct/slice field dynamically via env.Layout (zero hardcoded
// offsets or enum numbers), deduplicates static rodata per pack, and hashes
// compiled shader payload digests into PackFacts so prekey caching stays sound.

package codegen

import (
	"encoding/binary"
	"sort"
	"strconv"

	"mk/internal/llvm"
	"mk/internal/mir"
	"mk/internal/source"
	"mk/internal/types"
)

// gpuCall lowers std.gpu.{ShaderOf, BytesOf, SliceBytes, VertexLayoutOf, When:*}.
func (fg *fnGen) gpuCall(key string, t *mir.Terminator, args []value) bool {
	switch key {
	case "std.gpu.BytesOf":
		fg.gpuBytesOf(t, args)
		return true
	case "std.gpu.SliceBytes", "std.gpu.SliceBytesMut":
		fg.gpuSliceBytes(t, args)
		return true
	case "std.gpu.VertexLayoutOf":
		fg.gpuVertexLayoutOf(t, args)
		return true
	case "std.gpu.ShaderOf":
		fg.gpuShaderOf(t)
		return true
	case "std.gpu.When:IsPresent", "std.gpu.When:None", "std.gpu.When:Some", "std.gpu.When:Get", "std.gpu.When:Set":
		fg.gpuWhenCall(key, t, args)
		return true
	}
	return false
}

// gpuWhenCall lowers std.gpu.When[Enabled, T].{IsPresent,None,Some,Get,Set} on CPU.
func (fg *fnGen) gpuWhenCall(key string, t *mir.Terminator, args []value) {
	g, m := fg.g, fg.g.m
	gargs := fg.b.GenericArgs[t.Callee.Fn.Args.Start:t.Callee.Fn.Args.End()]
	if len(gargs) != 2 || !gargs[0].IsConst || gargs[0].Const.Kind != types.CAValue || gargs[1].IsConst {
		source.ICEf(fg.spanOf(t.Span), "codegen: %s missing concrete generic arguments", key)
	}
	cv := g.env.Consts().Get(gargs[0].Const.Value)
	enabled := len(cv.Bytes) > 0 && cv.Bytes[0] != 0
	elemT := gargs[1].Type

	switch key {
	case "std.gpu.When:IsPresent":
		var bit uint64
		if enabled {
			bit = 1
		}
		d, _ := fg.placeAddr(t.Dest)
		fg.store(d, value{t: types.Bool, kind: rScalar, v: m.ConstInt(m.I(1), bit)})
		fg.cur.Br(fg.blocks[t.Target])
	case "std.gpu.When:None":
		if enabled {
			msg := fg.strValue("gpu.When[true, T].None(): cannot construct None when Enabled is true")
			fg.panicCall(types.PanicExplicit, &msg)
			return
		}
		// When[false, T] is zero-sized (rZero); nothing to store.
		fg.cur.Br(fg.blocks[t.Target])
	case "std.gpu.When:Some":
		if !enabled {
			msg := fg.strValue("gpu.When[false, T].Some(): cannot construct Some when Enabled is false")
			fg.panicCall(types.PanicExplicit, &msg)
			return
		}
		if g.reprOf(elemT).kind != rZero {
			d, _ := fg.placeAddr(t.Dest)
			fg.store(addr{v: d.v, align: max(d.align, max(g.env.Layout(elemT).Shape.Align, 1)), scope: d.scope}, args[0])
		}
		fg.cur.Br(fg.blocks[t.Target])
	case "std.gpu.When:Get":
		if !enabled {
			msg := fg.strValue("gpu.When[false, T].Get(): cannot read disabled gpu.When[false, T]")
			fg.panicCall(types.PanicExplicit, &msg)
			return
		}
		if g.reprOf(elemT).kind != rZero {
			src := addr{v: args[0].v, align: max(g.env.Layout(elemT).Shape.Align, 1)}
			v := fg.loadAtRaw(src, elemT)
			d, _ := fg.placeAddr(t.Dest)
			fg.store(d, v)
		}
		fg.cur.Br(fg.blocks[t.Target])
	case "std.gpu.When:Set":
		if !enabled {
			msg := fg.strValue("gpu.When[false, T].Set(): cannot write disabled gpu.When[false, T]")
			fg.panicCall(types.PanicExplicit, &msg)
			return
		}
		if g.reprOf(elemT).kind != rZero {
			dst := addr{v: args[0].v, align: max(g.env.Layout(elemT).Shape.Align, 1)}
			fg.store(dst, args[1])
		}
		fg.cur.Br(fg.blocks[t.Target])
	}
}

// gpuBytesOf reinterprets &T as []u8{ptr: v, len: SizeOf(T)}.
func (fg *fnGen) gpuBytesOf(t *mir.Terminator, args []value) {
	g, m := fg.g, fg.g.m
	elemT := g.tt.Get(args[0].t).Elem
	sz := g.env.Layout(elemT).Shape.Size
	d, _ := fg.placeAddr(t.Dest)
	fg.cur.Store(args[0].v, d.v, alignAt(d.align, 0))
	fg.cur.Store(m.ConstInt(m.I(64), sz), fg.gep(d.v, 8), alignAt(d.align, 8))
	fg.cur.Br(fg.blocks[t.Target])
}

// gpuSliceBytes reinterprets []T as []u8{ptr: xs.ptr, len: xs.len * SizeOf(T)}.
func (fg *fnGen) gpuSliceBytes(t *mir.Terminator, args []value) {
	g, m := fg.g, fg.g.m
	elemT := g.tt.Get(args[0].t).Elem
	sz := g.env.Layout(elemT).Shape.Size
	a := fg.addrOf(args[0])
	ptrV := fg.cur.Load(m.Ptr(), a.v, alignAt(a.align, 0))
	lenV := fg.loadLen(addr{v: fg.gep(a.v, 8), align: alignAt(a.align, 8), scope: a.scope}, args[0].t)
	byteLen := fg.cur.Bin(llvm.Mul, lenV, m.ConstInt(m.I(64), sz), llvm.Flags(0))
	d, _ := fg.placeAddr(t.Dest)
	fg.cur.Store(ptrV, d.v, alignAt(d.align, 0))
	fg.cur.Store(byteLen, fg.gep(d.v, 8), alignAt(d.align, 8))
	fg.cur.Br(fg.blocks[t.Target])
}

// gpuVertexLayoutOf emits a VertexLayout{stride, step, attributes} with a
// static rodata array of VertexAttribute entries derived from V's Attr[Loc, T] fields.
func (fg *fnGen) gpuVertexLayoutOf(t *mir.Terminator, args []value) {
	g, m := fg.g, fg.g.m
	gargs := fg.b.GenericArgs[t.Callee.Fn.Args.Start:t.Callee.Fn.Args.End()]
	if len(gargs) != 1 || gargs[0].IsConst {
		source.ICEf(fg.spanOf(t.Span), "codegen: VertexLayoutOf missing concrete vertex type argument")
	}
	vType := gargs[0].Type
	vLay := g.env.Layout(vType)
	destT := fg.b.PlaceType(t.Dest)
	destLay := g.env.Layout(destT)

	// Locate VertexAttribute struct type from VertexLayout.attributes: []VertexAttribute.
	attrSliceT := destLay.Fields[2].Type
	attrT := g.tt.Get(attrSliceT).Elem
	arrPtr, attrCount := g.vertexAttrArrayGlobal(vType, attrT)

	d, _ := fg.placeAddr(t.Dest)
	// Field 0: stride: int
	f0 := destLay.Fields[0]
	fg.cur.Store(m.ConstInt(m.I(64), vLay.Shape.Size), fg.gep(d.v, f0.Offset), alignAt(d.align, f0.Offset))
	// Field 1: step: StepMode
	f1 := destLay.Fields[1]
	fg.store(addr{v: fg.gep(d.v, f1.Offset), align: alignAt(d.align, f1.Offset), scope: d.scope}, args[0])
	// Field 2: attributes: []VertexAttribute
	f2 := destLay.Fields[2]
	fg.cur.Store(arrPtr, fg.gep(d.v, f2.Offset), alignAt(d.align, f2.Offset))
	fg.cur.Store(m.ConstInt(m.I(64), uint64(attrCount)), fg.gep(d.v, f2.Offset+8), alignAt(d.align, f2.Offset+8))
	fg.cur.Br(fg.blocks[t.Target])
}

type vlayoutEntry struct {
	ptr   llvm.Value
	count int
}

func (g *packGen) constArgInt(a types.ConstArg) int64 {
	switch a.Kind {
	case types.CAValue:
		return g.constIntVal(a.Value)
	case types.CASizeOf:
		if a.Type != types.NoType && a.Type != types.Poison {
			return int64(g.env.Layout(a.Type).Shape.Size)
		}
	}
	return 0
}

func (g *packGen) vertexAttrArrayGlobal(vType, attrT types.TypeID) (llvm.Value, int) {
	vty := g.tt.Get(vType)
	sd, ok := g.items.Get(vty.Item).Decl.(*types.StructDecl)
	if !ok {
		source.ICEf(source.Span{}, "codegen: VertexLayoutOf type %s is not a struct", g.tt.TypeString(vType, nil))
	}
	vLay := g.env.Layout(vType)
	attrLay := g.env.Layout(attrT)
	attrSize := int(attrLay.Shape.Size)
	if ent, ok := g.vlayoutGlobals[vType]; ok {
		return ent.ptr, ent.count
	}
	if g.vlayoutGlobals == nil {
		g.vlayoutGlobals = map[types.TypeID]vlayoutEntry{}
	}

	type attrRec struct {
		loc int64
		fmt string
		off uint64
	}
	var attrs []attrRec
	for i := range sd.Fields {
		ft := vLay.Fields[i].Type
		fty := g.tt.Get(ft)
		// Loop-unwrap nested conditional vertex attributes `gpu.When[E1, gpu.When[E2, Attr[Loc, T]]]`.
		disabled := false
		for depth := 0; depth < 32; depth++ {
			if fty.Kind != types.KNamed || fty.Item == types.NoItem || len(fty.Args) != 2 || !fty.Args[0].IsConst || fty.Args[1].IsConst {
				break
			}
			fit := g.items.Get(fty.Item)
			fmod := g.items.Module(fit.Module)
			if fmod == nil || fmod.Path != "std.gpu" || g.tt.Interner().Str(fit.Name) != "When" {
				break
			}
			if fty.Args[0].Const.Kind != types.CAValue {
				break
			}
			cv := g.env.Consts().Get(fty.Args[0].Const.Value)
			if len(cv.Bytes) == 0 || cv.Bytes[0] == 0 {
				disabled = true
				break
			}
			ft = fty.Args[1].Type
			fty = g.tt.Get(ft)
		}
		if disabled {
			continue
		}
		if fty.Kind != types.KNamed || fty.Item == types.NoItem || len(fty.Args) != 2 || !fty.Args[0].IsConst || fty.Args[1].IsConst {
			continue // explicit padding field
		}
		fit := g.items.Get(fty.Item)
		fmod := g.items.Module(fit.Module)
		if fmod == nil || fmod.Path != "std.gpu" || g.tt.Interner().Str(fit.Name) != "Attr" {
			continue // explicit padding field
		}
		attrs = append(attrs, attrRec{
			loc: g.constArgInt(fty.Args[0].Const),
			fmt: g.vertexFormatVariantName(fty.Args[1].Type),
			off: vLay.Fields[i].Offset,
		})
	}

	raw := make([]byte, len(attrs)*attrSize)
	for i, a := range attrs {
		base := i * attrSize
		// VertexAttribute fields: 0=location (int), 1=format (VertexFormat), 2=offset (int)
		types.StoreUint(raw[base+int(attrLay.Fields[0].Offset):], 8, uint64(a.loc))
		g.writeEnum(raw[base:], attrLay.Fields[1].Offset, attrLay.Fields[1].Type, a.fmt)
		types.StoreUint(raw[base+int(attrLay.Fields[2].Offset):], 8, a.off)
	}

	var ptr llvm.Value
	if len(raw) == 0 {
		ptr = g.m.ConstIntToPtr(uint64(max(attrLay.Shape.Align, 1)))
	} else {
		g.nconst++
		init := g.m.Bytes(raw)
		gl := g.m.AddGlobal("mk.gpu.vl."+strconv.Itoa(g.nconst), llvm.GlobalAttrs{
			Linkage: llvm.Private, Constant: true, UnnamedAddr: true,
			Align: max(attrLay.Shape.Align, 1), Type: init.Ty, Init: init,
		})
		ptr = g.m.GlobalRef(gl)
	}
	g.vlayoutGlobals[vType] = vlayoutEntry{ptr: ptr, count: len(attrs)}
	return ptr, len(attrs)
}

// gpuShaderOf loads the static CompiledShader rodata global for the shader
// entry passed to gpu.ShaderOf(Entry) into Dest.
func (fg *fnGen) gpuShaderOf(t *mir.Terminator) {
	g := fg.g
	item, args, ok := presentTarget(fg.b, g.env.Consts(), t)
	if !ok {
		source.ICEf(fg.spanOf(t.Span), "codegen: std.gpu.ShaderOf argument is not a direct shader reference")
	}
	sym := g.u.Funcs[g.funcIndex(item, args)].Symbol
	sd := g.u.Shaders[sym]
	if sd == nil {
		source.ICEf(fg.spanOf(t.Span), "codegen: missing compiled GPU shader payload for %s", sym)
	}
	destT := fg.b.PlaceType(t.Dest)
	destLay := g.env.Layout(destT)
	glPtr := g.compiledShaderGlobal(sym, sd, destT)
	d, _ := fg.placeAddr(t.Dest)
	fg.memcpy(d, addr{v: glPtr, align: max(destLay.Shape.Align, 1)}, destLay.Shape.Size)
	fg.cur.Br(fg.blocks[t.Target])
}

func (g *packGen) compiledShaderGlobal(sym string, sd *CompiledShaderData, shaderT types.TypeID) llvm.Value {
	if v, ok := g.shaderGlobals[sym]; ok {
		return v
	}
	if g.shaderGlobals == nil {
		g.shaderGlobals = map[string]llvm.Value{}
	}
	lay := g.env.Layout(shaderT)
	rb := newRodata(int(lay.Shape.Size))

	// Static byte blobs for SPIR-V, DXIL, and entry name.
	spirvPtr := g.slicePtrGlobal(sd.Spirv, 4)
	dxilPtr := g.slicePtrGlobal(sd.Dxil, 4)
	entryPtr := g.slicePtrGlobal([]byte(sd.Entry), 1)

	// Lookup fields by index matching std/gpu/shader_types.mk CompiledShader:
	//  0: code (ShaderCode{spirv, dxil})
	//  1: stage (Stage)
	//  2: entry (str)
	//  3: workgroup_size ([3]u32)
	//  4: workgroup_bytes (u32)
	//  5: immediate_size (u32)
	//  6: bindings ([]ShaderBindingInfo)
	//  7: vertex_inputs ([]ShaderVertexInputInfo)
	//  8..15: uses_* (bool)
	// 16: subgroup_ops (u32)
	// 17: sealed (u8)
	fCode := lay.Fields[0]
	codeLay := g.env.Layout(fCode.Type)
	rb.putSlice(fCode.Offset+codeLay.Fields[0].Offset, spirvPtr, uint64(len(sd.Spirv)))
	rb.putSlice(fCode.Offset+codeLay.Fields[1].Offset, dxilPtr, uint64(len(sd.Dxil)))

	g.writeEnum(rb.buf, lay.Fields[1].Offset, lay.Fields[1].Type, sd.Stage)
	rb.putSlice(lay.Fields[2].Offset, entryPtr, uint64(len(sd.Entry)))

	wgOff := lay.Fields[3].Offset
	binary.LittleEndian.PutUint32(rb.buf[wgOff+0:], sd.WorkgroupSize[0])
	binary.LittleEndian.PutUint32(rb.buf[wgOff+4:], sd.WorkgroupSize[1])
	binary.LittleEndian.PutUint32(rb.buf[wgOff+8:], sd.WorkgroupSize[2])
	binary.LittleEndian.PutUint32(rb.buf[lay.Fields[4].Offset:], sd.WorkgroupBytes)
	binary.LittleEndian.PutUint32(rb.buf[lay.Fields[5].Offset:], sd.ImmediateSize)

	bindElemT := g.tt.Get(lay.Fields[6].Type).Elem
	bindPtr := g.shaderBindingsGlobal(sd.Bindings, bindElemT)
	rb.putSlice(lay.Fields[6].Offset, bindPtr, uint64(len(sd.Bindings)))

	viElemT := g.tt.Get(lay.Fields[7].Type).Elem
	viPtr := g.shaderVertexInputsGlobal(sd.VertexInputs, viElemT)
	rb.putSlice(lay.Fields[7].Offset, viPtr, uint64(len(sd.VertexInputs)))

	putBool := func(fi int, v bool) {
		if v {
			rb.buf[lay.Fields[fi].Offset] = 1
		}
	}
	putBool(8, sd.UsesDrawParameters)
	putBool(9, sd.UsesRayQuery)
	putBool(10, sd.UsesInfNan)
	putBool(11, sd.UsesF16Arith)
	putBool(12, sd.UsesF16Storage)
	putBool(13, sd.UsesF16Uniform)
	putBool(14, sd.UsesStorageTexture)
	putBool(15, sd.UsesTexture3D)
	binary.LittleEndian.PutUint32(rb.buf[lay.Fields[16].Offset:], sd.SubgroupOps)

	init := rb.build(g.m)
	g.nconst++
	gl := g.m.AddGlobal("mk.gpu.sh."+strconv.Itoa(g.nconst), llvm.GlobalAttrs{
		Linkage: llvm.Private, Constant: true, UnnamedAddr: true,
		Align: max(lay.Shape.Align, 1), Type: init.Ty, Init: init,
	})
	ref := g.m.GlobalRef(gl)
	g.shaderGlobals[sym] = ref
	return ref
}

func (g *packGen) slicePtrGlobal(b []byte, align uint32) llvm.Value {
	if len(b) == 0 {
		return g.m.ConstIntToPtr(uint64(max(align, 1)))
	}
	g.nconst++
	init := g.m.Bytes(b)
	gl := g.m.AddGlobal("mk.gpu.b."+strconv.Itoa(g.nconst), llvm.GlobalAttrs{
		Linkage: llvm.Private, Constant: true, UnnamedAddr: true,
		Align: max(align, 1), Type: init.Ty, Init: init,
	})
	return g.m.GlobalRef(gl)
}

func (g *packGen) shaderBindingsGlobal(bs []ShaderBindingData, elemT types.TypeID) llvm.Value {
	lay := g.env.Layout(elemT)
	if len(bs) == 0 {
		return g.m.ConstIntToPtr(uint64(max(lay.Shape.Align, 1)))
	}
	es := int(lay.Shape.Size)
	raw := make([]byte, len(bs)*es)
	for i, b := range bs {
		base := raw[i*es:]
		binary.LittleEndian.PutUint32(base[lay.Fields[0].Offset:], b.Group)
		binary.LittleEndian.PutUint32(base[lay.Fields[1].Offset:], b.Binding)
		base[lay.Fields[2].Offset] = b.Kind
		if b.ReadOnly {
			base[lay.Fields[3].Offset] = 1
		}
		if b.Dynamic {
			base[lay.Fields[4].Offset] = 1
		}
		if b.Comparison {
			base[lay.Fields[5].Offset] = 1
		}
		if b.Multisampled {
			base[lay.Fields[6].Offset] = 1
		}
		binary.LittleEndian.PutUint32(base[lay.Fields[7].Offset:], b.MinSize)
		binary.LittleEndian.PutUint32(base[lay.Fields[8].Offset:], b.Stride)
		g.writeEnum(base, lay.Fields[9].Offset, lay.Fields[9].Type, b.SampleType)
		g.writeEnum(base, lay.Fields[10].Offset, lay.Fields[10].Type, b.Dimension)
		g.writeEnum(base, lay.Fields[11].Offset, lay.Fields[11].Type, b.StorageFormat)
	}
	return g.slicePtrGlobal(raw, lay.Shape.Align)
}

func (g *packGen) shaderVertexInputsGlobal(vs []ShaderVertexInputData, elemT types.TypeID) llvm.Value {
	lay := g.env.Layout(elemT)
	if len(vs) == 0 {
		return g.m.ConstIntToPtr(uint64(max(lay.Shape.Align, 1)))
	}
	es := int(lay.Shape.Size)
	raw := make([]byte, len(vs)*es)
	for i, v := range vs {
		base := raw[i*es:]
		binary.LittleEndian.PutUint32(base[lay.Fields[0].Offset:], v.Location)
		binary.LittleEndian.PutUint32(base[lay.Fields[1].Offset:], v.Slot)
		g.writeEnum(base, lay.Fields[2].Offset, lay.Fields[2].Type, v.Format)
		binary.LittleEndian.PutUint32(base[lay.Fields[3].Offset:], v.Offset)
	}
	return g.slicePtrGlobal(raw, lay.Shape.Align)
}

// writeEnum writes the discriminant of enum variant named variantName into dst[off:].
func (g *packGen) writeEnum(dst []byte, off uint64, enumT types.TypeID, variantName string) {
	lay := g.env.Layout(enumT)
	ty := g.tt.Get(enumT)
	ed, ok := g.items.Get(ty.Item).Decl.(*types.EnumDecl)
	if !ok {
		return
	}
	in := g.tt.Interner()
	var discr uint64
	if variantName != "" {
		for vi, v := range ed.Variants {
			if in.Str(v.Name) == variantName {
				if vi < len(lay.Variants) {
					discr = lay.Variants[vi].Discr
				} else {
					discr = uint64(vi)
				}
				break
			}
		}
	}
	sz := int(lay.Tag.Size)
	if sz == 0 {
		sz = int(lay.Shape.Size)
	}
	if sz > 0 {
		types.StoreUint(dst[off+lay.Tag.Offset:], sz, discr)
	}
}

func (g *packGen) constIntVal(cid types.ConstID) int64 {
	cv := g.env.Consts().Get(cid)
	if cv == nil {
		return 0
	}
	if len(cv.Bytes) == 8 {
		return int64(binary.LittleEndian.Uint64(cv.Bytes))
	}
	if len(cv.Bytes) == 4 {
		return int64(int32(binary.LittleEndian.Uint32(cv.Bytes)))
	}
	return 0
}

func (g *packGen) vertexFormatVariantName(t types.TypeID) string {
	switch t {
	case types.F32:
		return "Float32"
	case types.I32:
		return "Sint32"
	case types.U32:
		return "Uint32"
	}
	ty := g.tt.Get(t)
	if ty.Kind != types.KNamed || ty.Item == types.NoItem {
		return "Float32"
	}
	name := g.tt.Interner().Str(g.items.Get(ty.Item).Name)
	switch name {
	case "Vec2f":
		return "Float32x2"
	case "Vec3f":
		return "Float32x3"
	case "Vec4f":
		return "Float32x4"
	case "Vec2i":
		return "Sint32x2"
	case "Vec3i":
		return "Sint32x3"
	case "Vec4i":
		return "Sint32x4"
	case "Vec2u":
		return "Uint32x2"
	case "Vec3u":
		return "Uint32x3"
	case "Vec4u":
		return "Uint32x4"
	case "Unorm8x2", "Unorm8x4", "Snorm8x2", "Snorm8x4", "Uint8x2", "Uint8x4",
		"Sint8x2", "Sint8x4", "Unorm16x2", "Unorm16x4", "Snorm16x2", "Snorm16x4",
		"Float16x2", "Float16x4":
		return name
	}
	return "Float32"
}

type rodataReloc struct {
	off uint64
	ptr llvm.Value
}

type rodataBuilder struct {
	buf    []byte
	relocs []rodataReloc
}

func newRodata(size int) *rodataBuilder {
	return &rodataBuilder{buf: make([]byte, size)}
}

func (r *rodataBuilder) putSlice(off uint64, ptr llvm.Value, length uint64) {
	r.relocs = append(r.relocs, rodataReloc{off: off, ptr: ptr})
	binary.LittleEndian.PutUint64(r.buf[off+8:], length)
}

func (r *rodataBuilder) build(m *llvm.Module) llvm.Value {
	sort.Slice(r.relocs, func(i, j int) bool { return r.relocs[i].off < r.relocs[j].off })
	var vals []llvm.Value
	var at uint64
	for _, rl := range r.relocs {
		if rl.off > at {
			vals = append(vals, m.Bytes(r.buf[at:rl.off]))
		}
		vals = append(vals, rl.ptr)
		at = rl.off + 8
	}
	if at < uint64(len(r.buf)) {
		vals = append(vals, m.Bytes(r.buf[at:]))
	}
	return m.ConstStruct(true, vals...)
}

// gpuFacts hashes every ShaderOf call's compiled shader payload digest inside
// pack p into PackFacts so prekey caching invalidates cleanly whenever a
// shader's SPIR-V or DXIL changes (including under MK_CACHE_VERIFY=1).
func gpuFacts(g *packGen, u *Unit, p int, env Env, h *source.Hasher) {
	items := env.Items()
	h.String("gpu-shaders")
	for _, fi := range u.Packs[p] {
		b := u.Funcs[fi].Body
		if b == nil {
			continue
		}
		for bi := range b.Blocks {
			t := &b.Blocks[bi].Term
			if t.Kind != mir.TermCall || t.Callee.Kind != mir.CallDirect {
				continue
			}
			it := items.Get(t.Callee.Fn.Item)
			if it == nil || it.Key.String() != "std.gpu.ShaderOf" {
				continue
			}
			item, args, ok := presentTarget(b, env.Consts(), t)
			if !ok {
				continue
			}
			sym := u.Funcs[g.funcIndex(item, args)].Symbol
			h.String(sym)
			if sd := u.Shaders[sym]; sd != nil {
				h.Hash(sd.Hash)
			} else {
				h.Hash(source.Hash{})
			}
		}
	}
}
