// Why: Mk shader entry points discovered during monomorphization must be
// compiled into verified SPIR-V 1.6 and signed DXIL bytecode before LLVM
// codegen embeds them via std.gpu.ShaderOf(...), cached deterministically in
// cache.KindGPU with full MK_CACHE_VERIFY=1 soundness.
//
// What: world.compileShaders (Stage 8.5), parallel shader compilation over
// gpuir -> spirv + hlsl -> dxc, KindGPU cache encode/decode + verify,
// --emit-gpu artifact dumping, and gpuir.Module -> codegen.CompiledShaderData
// reflection conversion.
//
// How: scans mono.Instances for concrete `shader` entry points (zero work and
// zero DXC probing when a build has no shaders), compiles each concurrently
// bounded by w.sem, and returns a map keyed by Instance.Symbol.

package driver

import (
	"bytes"
	"context"
	"encoding/binary"
	"fmt"
	"path/filepath"
	"sync"

	"mk/internal/cache"
	"mk/internal/codegen"
	"mk/internal/diag"
	"mk/internal/gpuir"
	"mk/internal/hlsl"
	"mk/internal/mir"
	"mk/internal/mono"
	"mk/internal/source"
	"mk/internal/spirv"
	"mk/internal/toolchain"
	"mk/internal/types"
)

type gpuCompileEnv struct {
	w     *world
	insts *mono.Instances
}

func (e *gpuCompileEnv) Table() *types.Table        { return e.w.tab }
func (e *gpuCompileEnv) Items() *types.Items        { return e.w.items }
func (e *gpuCompileEnv) Consts() *types.ConstTable  { return e.w.tab.Consts() }
func (e *gpuCompileEnv) Interner() *source.Interner { return e.w.in }
func (e *gpuCompileEnv) Layout(t types.TypeID) *types.Layout {
	l := e.w.sem5.chk.Layout(t)
	return &l
}
func (e *gpuCompileEnv) LookupInstance(item types.ItemID, args []types.GenericArg) (*gpuir.Instance, bool) {
	idx, ok := e.insts.Find(item, args)
	if !ok {
		return nil, false
	}
	ins := &e.insts.List[idx]
	return &gpuir.Instance{
		Item:   ins.Item,
		Args:   ins.Args,
		Body:   ins.Body,
		Symbol: ins.Symbol,
		Name:   ins.Name,
	}, true
}

type gpuCompileMeta struct {
	hasShaders  bool
	haveDXC     bool
	dxcIdentity source.Hash
}

// compileShaders runs Stage 8.5 over all concrete shader entry points in insts,
// after post-mono GPU validation of concrete generic shaders and host intrinsics.
func (w *world) compileShaders(ctx context.Context, insts *mono.Instances, st *cache.Store, binName string) (map[string]*codegen.CompiledShaderData, gpuCompileMeta, []*diag.Diagnostic) {
	if postDiags := w.validatePostMonoGPU(insts); len(postDiags) > 0 {
		return nil, gpuCompileMeta{}, postDiags
	}
	var shaderIdx []int
	for i := range insts.List {
		ins := &insts.List[i]
		if ins.Body == nil || ins.ShareOf > 0 {
			continue
		}
		it := w.items.Get(ins.Item)
		if it == nil {
			continue
		}
		if fd, ok := it.Decl.(*types.FuncDecl); ok && fd.Sig.IsShader() {
			shaderIdx = append(shaderIdx, i)
		}
	}
	if len(shaderIdx) == 0 {
		return nil, gpuCompileMeta{}, nil
	}

	// Discover DXC lazily only when the build actually contains GPU shaders.
	dxc, dxcErr := toolchain.DiscoverDXC(w.cfg.DXCPath)
	haveDXC := dxcErr == nil
	if !haveDXC && w.cfg.RequireDXIL {
		return nil, gpuCompileMeta{}, []*diag.Diagnostic{diag.New(diag.E1306, source.Span{}, fmt.Sprintf("DXIL required (--require-dxil) but %v", dxcErr))}
	}
	meta := gpuCompileMeta{hasShaders: true, haveDXC: haveDXC, dxcIdentity: dxc.Identity}

	var dumps []gpuDump
	if w.cfg.EmitGPUDir != "" {
		dumps = make([]gpuDump, len(shaderIdx))
	}

	env := &gpuCompileEnv{w: w, insts: insts}
	results := make([]*codegen.CompiledShaderData, len(shaderIdx))
	diagsPer := make([][]*diag.Diagnostic, len(shaderIdx))

	var wg sync.WaitGroup
	for pos, fi := range shaderIdx {
		wg.Add(1)
		w.sem <- struct{}{}
		ins := &insts.List[fi]
		go func(pos int, ins *mono.Instance) {
			defer wg.Done()
			defer func() { <-w.sem }()
			if ie := source.Guard("gpu compile "+ins.Name, source.Span{}, func() {
				var dump gpuDump
				if dumps != nil {
					dump = make(gpuDump)
					dumps[pos] = dump
				}
				sd, ds := w.compileOneShader(ctx, env, ins, dxc, haveDXC, st, dump)
				results[pos] = sd
				diagsPer[pos] = ds
			}); ie != nil {
				diagsPer[pos] = append(diagsPer[pos], diag.FromInternal(ie))
			}
		}(pos, ins)
	}
	wg.Wait()

	var allDiags []*diag.Diagnostic
	out := make(map[string]*codegen.CompiledShaderData, len(shaderIdx))
	for pos, fi := range shaderIdx {
		if len(diagsPer[pos]) > 0 {
			allDiags = append(allDiags, diagsPer[pos]...)
			continue
		}
		out[insts.List[fi].Symbol] = results[pos]
	}
	if len(allDiags) > 0 {
		return nil, gpuCompileMeta{}, allDiags
	}
	if dumps != nil {
		dir := filepath.Join(w.cfg.EmitGPUDir, binName)
		if err := publishGPUDumps(dir, dumps); err != nil {
			return nil, gpuCompileMeta{}, []*diag.Diagnostic{diag.New(diag.E1306, source.Span{}, fmt.Sprintf("writing --emit-gpu artifacts in %s: %v", dir, err))}
		}
	}
	return out, meta, nil
}

func (w *world) compileOneShader(
	ctx context.Context,
	env *gpuCompileEnv,
	ins *mono.Instance,
	dxc toolchain.DXC,
	haveDXC bool,
	st *cache.Store,
	dump gpuDump,
) (*codegen.CompiledShaderData, []*diag.Diagnostic) {
	mod, ds := gpuir.Compile(env, &gpuir.Instance{
		Item:   ins.Item,
		Args:   ins.Args,
		Body:   ins.Body,
		Symbol: ins.Symbol,
		Name:   ins.Name,
	})
	if len(ds) > 0 {
		return nil, ds
	}

	// Build KindGPU cache key.
	kh := source.NewHasher("mk.gpu.shader.v1")
	kh.Hash(w.buildID())
	kh.String(spirv.EmitterVersion)
	kh.String(hlsl.EmitterVersion)
	kh.Bool(haveDXC)
	kh.Hash(dxc.Identity)
	irHash := mod.Hash()
	kh.Hash(source.Hash(irHash))
	cacheKey := kh.Sum()

	compileFresh := func() ([]byte, []byte, string, []*diag.Diagnostic) {
		spvBytes, sds := spirv.Emit(mod)
		if len(sds) > 0 {
			return nil, nil, "", sds
		}
		hlslRes, hds := hlsl.Emit(mod)
		if len(hds) > 0 {
			return nil, nil, "", hds
		}
		var dxilBytes []byte
		if haveDXC {
			var err error
			dxilBytes, err = toolchain.CompileDXIL(ctx, dxc, hlslRes.Source, hlslRes.Entry, hlslRes.Profile, hlslRes.ExtraFlags)
			if err != nil {
				return nil, nil, hlslRes.Source, []*diag.Diagnostic{
					diag.New(diag.E1306, mod.Span, fmt.Sprintf("DXC failed for shader `%s` (%s): %v", ins.Name, hlslRes.Profile, err)),
				}
			}
		}
		return spvBytes, dxilBytes, hlslRes.Source, nil
	}

	var spvBytes, dxilBytes []byte
	var hlslSrc string
	var cachedPayload []byte
	canCache := st != nil && !w.cfg.NoCache && !w.buildID().IsZero()
	hit := false
	if canCache {
		if raw, ok, err := st.Get(cache.KindGPU, cacheKey); err == nil && ok {
			if s, d, ok2 := decodeGPUCachePayload(raw); ok2 {
				spvBytes, dxilBytes, cachedPayload, hit = s, d, raw, true
			}
		}
	}

	if !hit || w.cfg.CacheVerify || dump != nil {
		freshSpv, freshDxil, freshHlsl, fds := compileFresh()
		if len(fds) > 0 {
			return nil, fds
		}
		freshPayload := encodeGPUCachePayload(freshSpv, freshDxil)
		if hit && w.cfg.CacheVerify && !bytes.Equal(cachedPayload, freshPayload) {
			if canCache && st.RemoveFile(cache.KindGPU, cacheKey) == nil {
				_ = st.Put(cache.KindGPU, cacheKey, freshPayload)
			}
			return nil, []*diag.Diagnostic{diag.FromInternal(&source.InternalError{
				Where: "cache verify",
				What:  fmt.Sprintf("KindGPU cache mismatch for shader %s (%s)", ins.Name, cacheKey.String()[:16]),
			})}
		}
		spvBytes, dxilBytes, hlslSrc = freshSpv, freshDxil, freshHlsl
		if !hit && canCache {
			_ = st.Put(cache.KindGPU, cacheKey, freshPayload)
		}
		cachedPayload = freshPayload
	}

	if dump != nil {
		base := sanitizeShaderFile(ins.Symbol)
		dump[base+".gpuir"] = []byte(mod.String())
		dump[base+".spv"] = spvBytes
		dump[base+".spvasm"] = []byte(spirv.Disassemble(spvBytes))
		if hlslSrc != "" {
			dump[base+".hlsl"] = []byte(hlslSrc)
		}
		if len(dxilBytes) > 0 {
			dump[base+".dxil"] = dxilBytes
		}
	}

	sh := source.NewHasher("mk.gpu.payload.v2")
	sh.Hash(source.Hash(irHash))
	sh.Bytes(cachedPayload)
	sd := buildCompiledShaderData(mod, spvBytes, dxilBytes, sh.Sum())
	return sd, nil
}

func encodeGPUCachePayload(spv, dxil []byte) []byte {
	out := make([]byte, 8+len(spv)+len(dxil))
	binary.LittleEndian.PutUint32(out[0:4], uint32(len(spv)))
	copy(out[4:4+len(spv)], spv)
	off := 4 + len(spv)
	binary.LittleEndian.PutUint32(out[off:off+4], uint32(len(dxil)))
	copy(out[off+4:], dxil)
	return out
}

func decodeGPUCachePayload(raw []byte) (spv, dxil []byte, ok bool) {
	if len(raw) < 8 {
		return nil, nil, false
	}
	sl := int(binary.LittleEndian.Uint32(raw[0:4]))
	if sl < 0 || 4+sl+4 > len(raw) {
		return nil, nil, false
	}
	dl := int(binary.LittleEndian.Uint32(raw[4+sl : 8+sl]))
	if dl < 0 || 8+sl+dl != len(raw) {
		return nil, nil, false
	}
	spv = append([]byte(nil), raw[4:4+sl]...)
	if dl > 0 {
		dxil = append([]byte(nil), raw[8+sl:8+sl+dl]...)
	}
	return spv, dxil, true
}

func sanitizeShaderFile(sym string) string {
	b := make([]byte, 0, len(sym)+9)
	for i := 0; i < len(sym); i++ {
		c := sym[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' || c == '-' || c == '.' {
			b = append(b, c)
		} else {
			b = append(b, '_')
		}
	}
	b = append(b, '_')
	b = append(b, source.HashString("mk.gpu.file.v1", sym).String()[:8]...)
	return string(b)
}

func buildCompiledShaderData(m *gpuir.Module, spv, dxil []byte, payloadHash source.Hash) *codegen.CompiledShaderData {
	stageName := "Compute"
	switch m.Stage {
	case gpuir.StageVertex:
		stageName = "Vertex"
	case gpuir.StageFragment:
		stageName = "Fragment"
	}
	var binds []codegen.ShaderBindingData
	for _, b := range m.Bindings {
		bd := codegen.ShaderBindingData{
			Group:         b.Group,
			Binding:       b.Slot,
			ReadOnly:      b.ReadOnly,
			MinSize:       b.MinSize,
			Stride:        b.Stride,
			SampleType:    sampleTypeName(b.SampleKind),
			Dimension:     viewDimName(b.Dim),
			StorageFormat: storageFmtName(b.StorageFmt),
		}
		switch b.Kind {
		case gpuir.BindUniform:
			bd.Kind = 1
		case gpuir.BindDynamicUniform:
			bd.Kind = 1
			bd.Dynamic = true
		case gpuir.BindStorageRO, gpuir.BindStorageRW:
			bd.Kind = 2
		case gpuir.BindTexture:
			bd.Kind = 3
			bd.Multisampled = b.Dim == gpuir.Dim2DMS
		case gpuir.BindSampler:
			bd.Kind = 4
		case gpuir.BindCompareSampler:
			bd.Kind = 4
			bd.Comparison = true
		case gpuir.BindAccelStruct:
			bd.Kind = 5
		case gpuir.BindStorageTexRO, gpuir.BindStorageTexRW:
			bd.Kind = 6
		}
		binds = append(binds, bd)
	}
	var vinputs []codegen.ShaderVertexInputData
	if m.Stage == gpuir.StageVertex {
		for _, in := range m.Inputs {
			if in.Builtin != gpuir.BuiltinNone {
				continue
			}
			vinputs = append(vinputs, codegen.ShaderVertexInputData{
				Location: in.Location,
				Slot:     in.Slot,
				Format:   vtxFmtName(in.VertexFormat),
				Offset:   in.Offset,
			})
		}
	}
	return &codegen.CompiledShaderData{
		Spirv:              spv,
		Dxil:               dxil,
		Stage:              stageName,
		Entry:              m.Entry,
		WorkgroupSize:      m.Caps.WorkgroupSize,
		WorkgroupBytes:     m.Caps.WorkgroupBytes,
		ImmediateSize:      m.Caps.ImmediateSize,
		Bindings:           binds,
		VertexInputs:       vinputs,
		UsesDrawParameters: m.Caps.UsesDrawParams,
		UsesRayQuery:       m.Caps.UsesRayQuery,
		UsesInfNan:         m.Caps.UsesInfNan,
		UsesF16Arith:       m.Caps.UsesF16Arith,
		UsesF16Storage:     m.Caps.UsesF16Storage,
		UsesF16Uniform:     m.Caps.UsesF16Uniform,
		UsesStorageTexture: m.Caps.UsesStorageTex,
		UsesTexture3D:      m.Caps.UsesTex3D,
		SubgroupOps:        m.Caps.SubgroupOps,
		Hash:               payloadHash,
	}
}

func sampleTypeName(sk gpuir.TexSampleKind) string {
	switch sk {
	case gpuir.SampleUint:
		return "Uint"
	case gpuir.SampleSint:
		return "Sint"
	case gpuir.SampleDepth:
		return "Depth"
	default:
		return "Float"
	}
}

func viewDimName(d gpuir.TexDim) string {
	switch d {
	case gpuir.Dim2DArray:
		return "D2Array"
	case gpuir.Dim3D:
		return "D3"
	case gpuir.DimCube:
		return "Cube"
	case gpuir.DimCubeArray:
		return "CubeArray"
	default:
		return "D2"
	}
}

func storageFmtName(f gpuir.StorageTexFmt) string {
	switch f {
	case gpuir.FmtRgba8Unorm:
		return "Rgba8Unorm"
	case gpuir.FmtRgba8Snorm:
		return "Rgba8Snorm"
	case gpuir.FmtRgba8Uint:
		return "Rgba8Uint"
	case gpuir.FmtRgba8Sint:
		return "Rgba8Sint"
	case gpuir.FmtRgba16Float:
		return "Rgba16Float"
	case gpuir.FmtRgba16Uint:
		return "Rgba16Uint"
	case gpuir.FmtRgba16Sint:
		return "Rgba16Sint"
	case gpuir.FmtRgba32Float:
		return "Rgba32Float"
	case gpuir.FmtRgba32Uint:
		return "Rgba32Uint"
	case gpuir.FmtR32Float:
		return "R32Float"
	case gpuir.FmtR32Uint:
		return "R32Uint"
	case gpuir.FmtR32Sint:
		return "R32Sint"
	case gpuir.FmtRg32Float:
		return "Rg32Float"
	case gpuir.FmtRg32Uint:
		return "Rg32Uint"
	default:
		return "Rgba8Unorm"
	}
}

func vtxFmtName(f gpuir.VertexFormat) string {
	switch f {
	case gpuir.VtxFmtFloat32:
		return "Float32"
	case gpuir.VtxFmtFloat32x2:
		return "Float32x2"
	case gpuir.VtxFmtFloat32x3:
		return "Float32x3"
	case gpuir.VtxFmtFloat32x4:
		return "Float32x4"
	case gpuir.VtxFmtSint32:
		return "Sint32"
	case gpuir.VtxFmtSint32x2:
		return "Sint32x2"
	case gpuir.VtxFmtSint32x3:
		return "Sint32x3"
	case gpuir.VtxFmtSint32x4:
		return "Sint32x4"
	case gpuir.VtxFmtUint32:
		return "Uint32"
	case gpuir.VtxFmtUint32x2:
		return "Uint32x2"
	case gpuir.VtxFmtUint32x3:
		return "Uint32x3"
	case gpuir.VtxFmtUint32x4:
		return "Uint32x4"
	case gpuir.VtxFmtUnorm8x2:
		return "Unorm8x2"
	case gpuir.VtxFmtUnorm8x4:
		return "Unorm8x4"
	case gpuir.VtxFmtSnorm8x2:
		return "Snorm8x2"
	case gpuir.VtxFmtSnorm8x4:
		return "Snorm8x4"
	case gpuir.VtxFmtUint8x2:
		return "Uint8x2"
	case gpuir.VtxFmtUint8x4:
		return "Uint8x4"
	case gpuir.VtxFmtSint8x2:
		return "Sint8x2"
	case gpuir.VtxFmtSint8x4:
		return "Sint8x4"
	case gpuir.VtxFmtUnorm16x2:
		return "Unorm16x2"
	case gpuir.VtxFmtUnorm16x4:
		return "Unorm16x4"
	case gpuir.VtxFmtSnorm16x2:
		return "Snorm16x2"
	case gpuir.VtxFmtSnorm16x4:
		return "Snorm16x4"
	case gpuir.VtxFmtFloat16x2:
		return "Float16x2"
	case gpuir.VtxFmtFloat16x4:
		return "Float16x4"
	default:
		return "Float32"
	}
}

// validatePostMonoGPU enforces E1301/E1302/E1303 on concrete monomorphized
// instances so generic host wrappers (including std.gpu's UploadTyped/ReadTyped
// and generic Build[N, G, T](){ ShaderOf(K[N, G, T]) }) and generic GPU helpers
// instantiated at forbidden types (i64/f64/str/fn) can never bypass checks.
func (w *world) validatePostMonoGPU(insts *mono.Instances) []*diag.Diagnostic {
	if insts == nil || w.sem5 == nil || w.sem5.chk == nil {
		return nil
	}
	chk := w.sem5.chk
	var out []*diag.Diagnostic
	var gpuHostItems [5]types.ItemID
	gpuHostNames := [5]string{"BytesOf", "SliceBytes", "SliceBytesMut", "VertexLayoutOf", "ShaderOf"}
	hasAnyHost := false
	for i, name := range gpuHostNames {
		if id, ok := w.items.ByKey(types.ItemKey("std.gpu", name)); ok {
			gpuHostItems[i] = id
			hasAnyHost = true
		}
	}
	for i := range insts.List {
		ins := &insts.List[i]
		if ins.Body == nil || ins.ShareOf > 0 {
			continue
		}
		it := w.items.Get(ins.Item)
		if it == nil {
			continue
		}
		if fd, ok := it.Decl.(*types.FuncDecl); ok {
			// 1. Re-validate concrete generic shader signatures (workgroup dims, bindings, layouts).
			if fd.Sig.IsShader() && len(ins.Args) > 0 {
				out = append(out, chk.CheckShaderSignature(&fd.Sig, it.Span, ins.Args)...)
			}
			// 2. Re-validate concrete generic `gpu` helper locals against forbidden types.
			if fd.Sig.IsGPU() && !fd.Sig.IsShader() && len(ins.Args) > 0 {
				mod := w.items.Module(it.Module)
				isStdGPU := mod != nil && mod.Std && mod.Path == "std.gpu"
				if !isStdGPU {
					live := reachableMIRLocals(ins.Body)
					for li := 0; li < len(ins.Body.Locals); li++ {
						if !live[li] {
							continue
						}
						loc := ins.Body.Locals[li]
						if loc.Type == types.NoType || loc.Type == types.Poison {
							continue
						}
						allowRef := (li >= 1 && uint32(li) <= ins.Body.ParamCount) || loc.Kind == mir.LocalTemp
						if reason := chk.CheckGPUForbiddenType(loc.Type, allowRef); reason != "" {
							at := it.Span
							if loc.Span != mir.NoSpan && int(loc.Span) < len(ins.Body.Spans) {
								at = ins.Body.Spans[loc.Span]
							}
							out = append(out, diag.New(diag.E1301, at, fmt.Sprintf("instantiated `gpu` function `%s` uses unsupported type `%s`: %s", ins.Name, w.tab.TypeString(loc.Type, nil), reason)))
							break
						}
					}
				}
			}
		}
		if !hasAnyHost {
			continue
		}
		// 3. Re-validate concrete BytesOf / SliceBytes / SliceBytesMut / VertexLayoutOf calls.
		for bi := range ins.Body.Blocks {
			term := &ins.Body.Blocks[bi].Term
			if (term.Kind != mir.TermCall && term.Kind != mir.TermTailCall) || term.Callee.Kind != mir.CallDirect {
				continue
			}
			callee := term.Callee.Fn.Item
			for hi := 0; hi < 4; hi++ {
				if gpuHostItems[hi] == types.NoItem || callee != gpuHostItems[hi] {
					continue
				}
				gargs := ins.Body.GenericArgs[term.Callee.Fn.Args.Start:term.Callee.Fn.Args.End()]
				if len(gargs) == 1 && !gargs[0].IsConst {
					at := it.Span
					if term.Span != mir.NoSpan && int(term.Span) < len(ins.Body.Spans) {
						at = ins.Body.Spans[term.Span]
					}
					out = append(out, chk.CheckGPUHostIntrinsic(gpuHostNames[hi], gargs[0].Type, at)...)
				}
				break
			}
		}
	}
	// 4. Reject CPU code transitively calling or referencing a `gpu` helper
	//    that accesses any `gpu var` (GPU-invocation-private global).
	out = append(out, w.checkCPUCallsGPUVar(insts)...)
	return out
}

// checkCPUCallsGPUVar propagates `gpu var` usage backwards across non-shader
// `gpu` helper call edges and emits E1301 if any non-GPU/non-shader instance
// calls or takes a reference to a `gpu` helper that touches a `gpu var`.
func (w *world) checkCPUCallsGPUVar(insts *mono.Instances) []*diag.Diagnostic {
	n := len(insts.List)
	touches := make([]bool, n)
	varName := make([]string, n)
	isGPUHelper := make([]bool, n)
	isShader := make([]bool, n)

	for i := range insts.List {
		ins := &insts.List[i]
		if ins.Body == nil || ins.ShareOf > 0 {
			continue
		}
		it := w.items.Get(ins.Item)
		if it != nil {
			if fd, ok := it.Decl.(*types.FuncDecl); ok {
				isShader[i] = fd.Sig.IsShader()
				isGPUHelper[i] = fd.Sig.IsGPU() && !fd.Sig.IsShader()
			}
		}
		for bi := range ins.Body.Blocks {
			for si := range ins.Body.Blocks[bi].Stmts {
				rv := &ins.Body.Blocks[bi].Stmts[si].Rvalue
				if rv.Kind == mir.RvGlobalRef && rv.Item != types.NoItem {
					git := w.items.Get(rv.Item)
					if git != nil {
						if gd, ok := git.Decl.(*types.GlobalDecl); ok && gd.GPU {
							touches[i] = true
							if varName[i] == "" {
								varName[i] = w.in.Str(git.Name)
							}
						}
					}
				}
			}
		}
	}

	type edge struct {
		target int
		span   mir.SpanID
	}
	edges := make([][]edge, n)
	var walkConstFns func(cid types.ConstID, seen map[types.ConstID]bool, onFn func(types.FnRef))
	walkConstFns = func(cid types.ConstID, seen map[types.ConstID]bool, onFn func(types.FnRef)) {
		if cid == types.NoConst || seen[cid] {
			return
		}
		seen[cid] = true
		cv := w.tab.Consts().Get(cid)
		for _, rel := range cv.Relocs {
			switch rel.Kind {
			case types.RelocData:
				walkConstFns(rel.Data, seen, onFn)
			case types.RelocFn:
				onFn(rel.Fn)
			}
		}
	}
	addConstEdges := func(i int, cid types.ConstID, sp mir.SpanID) {
		if cid == types.NoConst {
			return
		}
		walkConstFns(cid, map[types.ConstID]bool{}, func(fn types.FnRef) {
			if tidx, ok := insts.Find(fn.Item, fn.Args); ok && tidx < n {
				edges[i] = append(edges[i], edge{target: tidx, span: sp})
			}
		})
	}
	scanOpConst := func(i int, op mir.Operand, sp mir.SpanID) {
		if op.Kind == mir.OpConst {
			addConstEdges(i, op.Const, sp)
		}
	}
	for i := range insts.List {
		ins := &insts.List[i]
		if ins.Body == nil || ins.ShareOf > 0 {
			continue
		}
		for bi := range ins.Body.Blocks {
			blk := &ins.Body.Blocks[bi]
			for si := range blk.Stmts {
				st := &blk.Stmts[si]
				rv := &st.Rvalue
				switch rv.Kind {
				case mir.RvFnRef:
					gargs := ins.Body.GenericArgs[rv.Fn.Args.Start:rv.Fn.Args.End()]
					if tidx, ok := insts.Find(rv.Fn.Item, gargs); ok && tidx < n {
						edges[i] = append(edges[i], edge{target: tidx, span: st.Span})
					}
				case mir.RvConstRef:
					if rv.Item != types.NoItem {
						if cit := w.items.Get(rv.Item); cit != nil {
							if cd, ok := cit.Decl.(*types.ConstDecl); ok && cd.HasValue {
								addConstEdges(i, cd.Value, st.Span)
							}
						}
					}
				case mir.RvGlobalRef:
					if rv.Item != types.NoItem {
						if git := w.items.Get(rv.Item); git != nil {
							if gd, ok := git.Decl.(*types.GlobalDecl); ok && !gd.GPU && gd.HasValue {
								addConstEdges(i, gd.Value, st.Span)
							}
						}
					}
				case mir.RvAggregate:
					for _, op := range ins.Body.Operands[rv.Ops.Start:rv.Ops.End()] {
						scanOpConst(i, op, st.Span)
					}
				}
				scanOpConst(i, rv.A, st.Span)
				scanOpConst(i, rv.B, st.Span)
			}
			t := &blk.Term
			switch t.Kind {
			case mir.TermSwitch:
				scanOpConst(i, t.On, t.Span)
			case mir.TermCall, mir.TermTailCall:
				if t.Callee.Kind == mir.CallDirect {
					gargs := ins.Body.GenericArgs[t.Callee.Fn.Args.Start:t.Callee.Fn.Args.End()]
					if tidx, ok := insts.Find(t.Callee.Fn.Item, gargs); ok && tidx < n {
						edges[i] = append(edges[i], edge{target: tidx, span: t.Span})
					}
				} else if t.Callee.Kind == mir.CallValue {
					scanOpConst(i, t.Callee.Value, t.Span)
				}
				for _, a := range ins.Body.Args[t.Args.Start:t.Args.End()] {
					scanOpConst(i, a.Operand, t.Span)
				}
			case mir.TermPanic:
				if t.HasMsg {
					scanOpConst(i, t.Msg, t.Span)
				}
			}
		}
	}

	// Propagate backwards through non-shader `gpu` helper edges.
	for changed := true; changed; {
		changed = false
		for i := 0; i < n; i++ {
			if !isGPUHelper[i] || touches[i] {
				continue
			}
			for _, e := range edges[i] {
				if isGPUHelper[e.target] && touches[e.target] {
					touches[i] = true
					varName[i] = varName[e.target]
					changed = true
					break
				}
			}
		}
	}

	var out []*diag.Diagnostic
	for i := 0; i < n; i++ {
		if isGPUHelper[i] || isShader[i] {
			continue
		}
		ins := &insts.List[i]
		if ins.Body == nil || ins.ShareOf > 0 {
			continue
		}
		it := w.items.Get(ins.Item)
		reported := map[int]bool{}
		for _, e := range edges[i] {
			if !isGPUHelper[e.target] || !touches[e.target] || reported[e.target] {
				continue
			}
			reported[e.target] = true
			at := source.Span{}
			if it != nil {
				at = it.Span
			}
			if e.span != mir.NoSpan && int(e.span) < len(ins.Body.Spans) {
				at = ins.Body.Spans[e.span]
			}
			calleeName := insts.List[e.target].Name
			out = append(out, diag.New(diag.E1301, at, fmt.Sprintf("CPU code cannot call `gpu` function `%s` because it accesses `gpu var` `%s` (GPU-invocation-private)", calleeName, varName[e.target])))
		}
	}
	return out
}

// reachableMIRLocals returns a bitset of MIR locals that are either parameters,
// the non-void return slot, or referenced in blocks reachable from EntryBlock
// (so dead locals inside monomorphization-pruned `if false` branches are ignored).
func reachableMIRLocals(b *mir.Body) []bool {
	live := make([]bool, len(b.Locals))
	if len(b.Blocks) == 0 {
		return live
	}
	mark := func(l mir.LocalID) {
		if int(l) < len(live) {
			live[l] = true
		}
	}
	markPlace := func(p mir.Place) {
		mark(p.Local)
		for _, pr := range b.Proj(p) {
			if pr.Kind == mir.ProjIndex {
				mark(mir.LocalID(pr.A))
			}
		}
	}
	markOp := func(o mir.Operand) {
		if o.Kind == mir.OpCopy || o.Kind == mir.OpMove {
			markPlace(o.Place)
		}
	}
	if len(b.Locals) > int(mir.ReturnLocal) && b.Locals[mir.ReturnLocal].Type != types.Void {
		mark(mir.ReturnLocal)
	}
	for li := uint32(1); li <= b.ParamCount && int(li) < len(live); li++ {
		live[li] = true
	}
	seen := make([]bool, len(b.Blocks))
	queue := []mir.BlockID{mir.EntryBlock}
	seen[mir.EntryBlock] = true
	push := func(bid mir.BlockID) {
		if bid != mir.NoBlock && int(bid) < len(b.Blocks) && !seen[bid] {
			seen[bid] = true
			queue = append(queue, bid)
		}
	}
	for len(queue) > 0 {
		bid := queue[0]
		queue = queue[1:]
		blk := &b.Blocks[bid]
		for si := range blk.Stmts {
			st := &blk.Stmts[si]
			if st.Kind != mir.StAssign {
				continue
			}
			markPlace(st.Place)
			rv := &st.Rvalue
			markOp(rv.A)
			markOp(rv.B)
			if rv.Kind == mir.RvRef || rv.Kind == mir.RvSlice || rv.Kind == mir.RvLen || rv.Kind == mir.RvDiscriminant {
				markPlace(rv.Place)
			}
			if rv.Kind == mir.RvAggregate {
				for _, op := range b.Operands[rv.Ops.Start:rv.Ops.End()] {
					markOp(op)
				}
			}
		}
		t := &blk.Term
		switch t.Kind {
		case mir.TermGoto:
			push(t.Target)
		case mir.TermSwitch:
			markOp(t.On)
			for ci := t.Cases.Start; ci < t.Cases.End(); ci++ {
				push(b.Cases[ci].Target)
			}
			push(t.Default)
		case mir.TermCall:
			markPlace(t.Dest)
			if t.Callee.Kind == mir.CallValue {
				markOp(t.Callee.Value)
			}
			for _, a := range b.Args[t.Args.Start:t.Args.End()] {
				markOp(a.Operand)
			}
			push(t.Target)
			if t.HasErr {
				push(t.Err.Block)
			}
		case mir.TermTailCall:
			if t.Callee.Kind == mir.CallValue {
				markOp(t.Callee.Value)
			}
			for _, a := range b.Args[t.Args.Start:t.Args.End()] {
				markOp(a.Operand)
			}
		case mir.TermTypeTest, mir.TermOnerrGuard:
			push(t.Yes)
			push(t.No)
		case mir.TermPanic:
			if t.HasMsg {
				markOp(t.Msg)
			}
		}
	}
	return live
}

// checkWalkShaders validates every concrete `shader` instance collected during
// the mk check / corpus instance walk through GPUIR, SPIR-V, and HLSL emission
// (pure Go; never invokes DXC) so mk check reports E1304 cross-module
// recursion, E1305 barrier divergence, and E1306 shader limits identically to
// mk build.
func (w *world) checkWalkShaders(insts *mono.Instances) []*diag.Diagnostic {
	if postDiags := w.validatePostMonoGPU(insts); len(postDiags) > 0 {
		return postDiags
	}
	env := &gpuCompileEnv{w: w, insts: insts}
	var out []*diag.Diagnostic
	for i := range insts.List {
		ins := &insts.List[i]
		if ins.Body == nil || ins.ShareOf > 0 {
			continue
		}
		it := w.items.Get(ins.Item)
		if it == nil {
			continue
		}
		fd, ok := it.Decl.(*types.FuncDecl)
		if !ok || !fd.Sig.IsShader() {
			continue
		}
		mod, ds := gpuir.Compile(env, &gpuir.Instance{
			Item:   ins.Item,
			Args:   ins.Args,
			Body:   ins.Body,
			Symbol: ins.Symbol,
			Name:   ins.Name,
		})
		if len(ds) > 0 {
			out = append(out, ds...)
			continue
		}
		if _, sds := spirv.Emit(mod); len(sds) > 0 {
			out = append(out, sds...)
			continue
		}
		if _, hds := hlsl.Emit(mod); len(hds) > 0 {
			out = append(out, hds...)
		}
	}
	return out
}
