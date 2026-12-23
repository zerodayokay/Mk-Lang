// Why: Vulkan 1.3 and std.gpu's runtime validator consume SPIR-V 1.6 binaries
// directly; emitting SPIR-V in pure Go eliminates any external glslang/DXC
// dependency for Vulkan, guarantees bit-for-bit determinism, and enforces exact
// minimal capability emission and std/gpu/spirv.mk structural limits.
//
// What: Emit(m *gpuir.Module) ([]byte, []*diag.Diagnostic), module section
// assembler, type/constant/pointer deduplication, buffer/push-constant layout
// lowering, global variable declaration, and SPIR-V 1.6 interface assembly.
//
// How: streams Sections 1..5 into separate word buffers while allocating IDs on
// demand, flattens Immediate[T] structs into scalar/vector PushConstant members
// to satisfy std/gpu/spirv.mk's SpvCheckPushConstant, separates Block-decorated
// buffer structs from logical local structs (bridging via OpCopyLogical), and
// emits all referenced globals into OpEntryPoint per SPIR-V 1.6 rules.

package spirv

import (
	"encoding/binary"
	"fmt"
	"sort"

	"mk/internal/diag"
	"mk/internal/gpuir"
)

// EmitterVersion is hashed into cache keys when SPIR-V codegen changes.
const EmitterVersion = "mk.spirv.1.6.v7"

// Structural limits matching std/gpu/spirv_types.mk (enforced at compile time
// with E1306 so emitted shaders never exceed std.gpu's runtime validator).
const (
	MaxTypes       = 32768
	MaxIntConsts   = 32768
	MaxDecorations = 131072
	MaxGlobals     = 4096
	MaxTypeDepth   = 64
	MaxTypeSize    = 0xFFFFFFFF
	MaxBound       = 4194304
)

// Emit compiles a structured gpuir.Module into a verified SPIR-V 1.6 binary.
func Emit(m *gpuir.Module) ([]byte, []*diag.Diagnostic) {
	e := &emitter{
		m:              m,
		nextID:         1,
		capsSet:        map[uint32]bool{},
		extsSet:        map[string]bool{},
		localTypes:     map[gpuir.TypeID]uint32{},
		bufTypes:       map[gpuir.TypeID]uint32{},
		ptrTypes:       map[[2]uint32]uint32{},
		fnTypes:        map[string]uint32{},
		intConsts:      map[[2]uint32]uint32{},
		f32Consts:      map[uint32]uint32{},
		f16Consts:      map[uint16]uint32{},
		nullConsts:     map[uint32]uint32{},
		imgTypes:       map[[7]uint32]uint32{},
		sampledImgType: map[uint32]uint32{},
		bindVars:       make([]uint32, len(m.Bindings)),
		bindBufTy:      make([]uint32, len(m.Bindings)),
		bindElemBufTy:  make([]uint32, len(m.Bindings)),
		bindImgTy:      make([]uint32, len(m.Bindings)),
		wgVars:         make([]uint32, len(m.Workgroups)),
		privVars:       make([]uint32, len(m.Privates)),
		inVars:         make([]uint32, len(m.Inputs)),
		outVars:        make([]uint32, len(m.Outputs)),
		funcIDs:        make([]uint32, len(m.Funcs)),
	}

	e.requireCap(CapShader)
	e.glslID = e.allocID()
	e.emitInst(&e.extInsts, OpExtInstImport, append([]uint32{e.glslID}, encodeString("GLSL.std.450")...)...)

	// Capabilities derived from Module.Caps.
	if m.Caps.UsesDrawParams {
		e.requireCap(CapDrawParameters)
	}
	if m.Caps.UsesRayQuery {
		e.requireCap(CapRayQueryKHR)
		e.requireExt("SPV_KHR_ray_query")
	}
	if m.Caps.UsesInfNan {
		e.requireCap(CapSignedZeroInfNanPreserve)
	}
	if m.Caps.UsesF16Arith {
		e.requireCap(CapFloat16)
	}
	if m.Caps.UsesF16Uniform {
		e.requireCap(CapUniformAndStorageBuffer16Bit)
	} else if m.Caps.UsesF16Storage {
		e.requireCap(CapStorageBuffer16BitAccess)
	}
	sg := m.Caps.SubgroupOps
	if sg != 0 {
		e.requireCap(CapGroupNonUniform)
		if sg&gpuir.SubgroupOpVote != 0 {
			e.requireCap(CapGroupNonUniformVote)
		}
		if sg&gpuir.SubgroupOpArithmetic != 0 {
			e.requireCap(CapGroupNonUniformArithmetic)
		}
		if sg&gpuir.SubgroupOpBallot != 0 {
			e.requireCap(CapGroupNonUniformBallot)
		}
		if sg&gpuir.SubgroupOpShuffle != 0 {
			e.requireCap(CapGroupNonUniformShuffle)
		}
		if sg&gpuir.SubgroupOpShuffleRelative != 0 {
			e.requireCap(CapGroupNonUniformShuffleRelative)
		}
		if sg&gpuir.SubgroupOpClustered != 0 {
			e.requireCap(CapGroupNonUniformClustered)
		}
		if sg&gpuir.SubgroupOpQuad != 0 {
			e.requireCap(CapGroupNonUniformQuad)
		}
	}

	// Pre-allocate function IDs so calls work in any order.
	for i := range m.Funcs {
		e.funcIDs[i] = e.allocID()
	}

	// Declare global variables (bindings, immediate, workgroups, stage I/O).
	e.emitGlobals()

	// Emit all helper functions first, then entry function.
	for i := range m.Funcs {
		if uint32(i) == m.EntryFunc {
			continue
		}
		e.emitFunc(uint32(i))
	}
	e.emitFunc(m.EntryFunc)
	if e.usesPfma {
		e.emitFuncDef(e.pfmaFnID, buildPreciseFmaFunc(m.Types))
	}

	// Entry point + execution modes (now we know all used builtins/globals).
	entryID := e.funcIDs[m.EntryFunc]
	var execModel uint32
	switch m.Stage {
	case gpuir.StageCompute:
		execModel = ExecModelGLCompute
		e.emitInst(&e.execModes, OpExecutionMode, entryID, ExecModeLocalSize,
			m.Caps.WorkgroupSize[0], m.Caps.WorkgroupSize[1], m.Caps.WorkgroupSize[2])
	case gpuir.StageVertex:
		execModel = ExecModelVertex
	case gpuir.StageFragment:
		execModel = ExecModelFragment
		e.emitInst(&e.execModes, OpExecutionMode, entryID, ExecModeOriginUpperLeft)
		for _, out := range m.Outputs {
			if out.Builtin == gpuir.BuiltinFragDepth {
				e.emitInst(&e.execModes, OpExecutionMode, entryID, ExecModeDepthReplacing)
				break
			}
		}
	}
	if m.Caps.UsesInfNan {
		e.emitInst(&e.execModes, OpExecutionMode, entryID, ExecModeSignedZeroInfNanPreserv, 32)
	}

	// OpEntryPoint lists EVERY global variable (SPIR-V 1.4+/1.6 requirement).
	epWords := []uint32{execModel, entryID}
	epWords = append(epWords, encodeString(m.Entry)...)
	epWords = append(epWords, e.ifaceVars...)
	e.emitInst(&e.entry, OpEntryPoint, epWords...)

	// Enforce std/gpu/spirv.mk structural caps at compile time (E1306).
	if e.typeCount > MaxTypes {
		e.err(fmt.Sprintf("compiled SPIR-V type count (%d) exceeds std.gpu limit of %d", e.typeCount, MaxTypes))
	}
	if e.intConstCount > MaxIntConsts {
		e.err(fmt.Sprintf("compiled SPIR-V integer constant count (%d) exceeds std.gpu limit of %d", e.intConstCount, MaxIntConsts))
	}
	if e.trackedDecCount > MaxDecorations {
		e.err(fmt.Sprintf("compiled SPIR-V tracked decoration count (%d) exceeds std.gpu limit of %d", e.trackedDecCount, MaxDecorations))
	}
	if len(e.ifaceVars) > MaxGlobals {
		e.err(fmt.Sprintf("compiled SPIR-V global variable count (%d) exceeds std.gpu limit of %d", len(e.ifaceVars), MaxGlobals))
	}
	if e.nextID > MaxBound {
		e.err(fmt.Sprintf("compiled SPIR-V ID bound (%d) exceeds std.gpu limit of %d", e.nextID, MaxBound))
	}
	e.checkTypeLimits()
	if len(e.diags) > 0 {
		return nil, e.diags
	}

	// Assemble strict SPIR-V 1.6 section order.
	var capWords []uint32
	var sortedCaps []uint32
	for c := range e.capsSet {
		sortedCaps = append(sortedCaps, c)
	}
	sort.Slice(sortedCaps, func(i, j int) bool { return sortedCaps[i] < sortedCaps[j] })
	for _, c := range sortedCaps {
		e.emitInst(&capWords, OpCapability, c)
	}

	var extWords []uint32
	var sortedExts []string
	for x := range e.extsSet {
		sortedExts = append(sortedExts, x)
	}
	sort.Strings(sortedExts)
	for _, x := range sortedExts {
		e.emitInst(&extWords, OpExtension, encodeString(x)...)
	}

	var memModel []uint32
	e.emitInst(&memModel, OpMemoryModel, AddressingLog, MemoryGLSL450)

	totalWords := 5 + len(capWords) + len(extWords) + len(e.extInsts) + len(memModel) +
		len(e.entry) + len(e.execModes) + len(e.names) + len(e.decs) +
		len(e.typesConsts) + len(e.globals) + len(e.funcs)

	out := make([]byte, totalWords*4)
	w := 0
	put := func(words ...uint32) {
		for _, v := range words {
			binary.LittleEndian.PutUint32(out[w*4:], v)
			w++
		}
	}
	put(MagicNumber, Version16, GeneratorMk, e.nextID, 0)
	put(capWords...)
	put(extWords...)
	put(e.extInsts...)
	put(memModel...)
	put(e.entry...)
	put(e.execModes...)
	put(e.names...)
	put(e.decs...)
	put(e.typesConsts...)
	put(e.globals...)
	put(e.funcs...)

	if err := Validate(out); err != nil {
		return nil, []*diag.Diagnostic{diag.New(diag.E1306, m.Span, "internal SPIR-V validation error: "+err.Error())}
	}
	return out, nil
}

type pushLeaf struct {
	memberIdx uint32
	typeID    gpuir.TypeID
	spvType   uint32
	offset    uint32
}

type emitter struct {
	m      *gpuir.Module
	nextID uint32
	glslID uint32
	diags  []*diag.Diagnostic

	capsSet map[uint32]bool
	extsSet map[string]bool

	// Section streams (concatenated in strict SPIR-V 1.6 order).
	extInsts    []uint32
	entry       []uint32
	execModes   []uint32
	names       []uint32
	decs        []uint32
	typesConsts []uint32
	globals     []uint32
	funcs       []uint32

	// Structural limit counters matching std/gpu/spirv.mk.
	typeCount       int
	intConstCount   int
	trackedDecCount int

	// Deduplication caches.
	localTypes     map[gpuir.TypeID]uint32
	bufTypes       map[gpuir.TypeID]uint32
	ptrTypes       map[[2]uint32]uint32
	fnTypes        map[string]uint32
	intConsts      map[[2]uint32]uint32 // [typeID, bits] -> constID
	f32Consts      map[uint32]uint32
	f16Consts      map[uint16]uint32
	boolTrueID     uint32
	boolFalseID    uint32
	nullConsts     map[uint32]uint32
	samplerTyID    uint32
	accelTyID      uint32
	mat4x3F32TyID  uint32
	imgTypes       map[[7]uint32]uint32 // deduplicate non-aggregate OpTypeImage
	sampledImgType map[uint32]uint32    // imgType -> OpTypeSampledImage

	// Declared global variables.
	ifaceVars     []uint32
	bindVars      []uint32
	bindBufTy     []uint32 // wrapper block struct type for storage/uniform
	bindElemBufTy []uint32 // element type inside storage runtime array
	bindImgTy     []uint32 // OpTypeImage for textures/storage textures
	wgVars        []uint32
	privVars      []uint32
	inVars        []uint32
	outVars       []uint32
	immVar        uint32
	immBlockTy    uint32
	immLeaves     []pushLeaf
	funcIDs       []uint32
	pfmaFnID      uint32
	usesPfma      bool

	// Lazy built-in input globals for draw parameters & subgroup built-ins.
	baseVertexVar   uint32
	baseInstanceVar uint32
	subgroupSizeVar uint32
	subgroupLaneVar uint32
	subgroupIdVar   uint32
	numSubgroupsVar uint32

	// Per-function active state during emitFunc.
	curFn       *gpuir.Func
	curLocalVar []uint32 // Function-scope OpVariable per gpuir.LocalID
	fnVars      []uint32 // OpVariable declarations emitted at top of function entry block
	fnBody      []uint32 // function instructions after entry OpLabel + fnVars
	terminated  bool
	loopBreak   []uint32
	loopCont    []uint32
}

func (e *emitter) err(msg string) {
	e.diags = append(e.diags, diag.New(diag.E1306, e.m.Span, msg))
}

// checkTypeLimits enforces std/gpu/spirv.mk's type depth (<= MaxTypeDepth) and
// type byte size (<= MaxTypeSize) across all emitted GPUIR types so oversized
// array/struct layouts are rejected at compile time with E1306 instead of
// truncating uint32 strides or failing at runtime.
func (e *emitter) checkTypeLimits() {
	n := len(e.m.Types.List)
	if n == 0 {
		return
	}
	sizes := make([]uint64, n)
	done := make([]bool, n)
	reported := false
	var check func(tid gpuir.TypeID, depth int) uint64
	check = func(tid gpuir.TypeID, depth int) uint64 {
		if reported {
			return 0
		}
		if depth >= MaxTypeDepth {
			e.err(fmt.Sprintf("compiled SPIR-V type nesting depth exceeds std.gpu limit of %d", MaxTypeDepth))
			reported = true
			return 0
		}
		if int(tid) >= n {
			return 0
		}
		if done[tid] {
			return sizes[tid]
		}
		t := e.m.Types.Get(tid)
		var sz uint64
		switch t.Kind {
		case gpuir.TyVoid:
			sz = 0
		case gpuir.TyBool, gpuir.TyI32, gpuir.TyU32, gpuir.TyF32:
			sz = 4
		case gpuir.TyF16:
			sz = 2
		case gpuir.TyVec:
			es := check(t.Elem, depth+1)
			sz = es * uint64(t.Len)
		case gpuir.TyArray:
			es := check(t.Elem, depth+1)
			if reported {
				return 0
			}
			stride := uint64(t.Stride)
			if stride == 0 {
				stride = es
			}
			if t.Len > 0 && stride > MaxTypeSize/uint64(t.Len) {
				e.err(fmt.Sprintf("compiled SPIR-V type size exceeds std.gpu limit of %d bytes", MaxTypeSize))
				reported = true
				return 0
			}
			sz = stride * uint64(t.Len)
		case gpuir.TyStruct:
			for _, f := range t.Fields {
				fs := check(f.Type, depth+1)
				if reported {
					return 0
				}
				if uint64(f.Offset) > MaxTypeSize-fs {
					e.err(fmt.Sprintf("compiled SPIR-V type size exceeds std.gpu limit of %d bytes", MaxTypeSize))
					reported = true
					return 0
				}
				if end := uint64(f.Offset) + fs; end > sz {
					sz = end
				}
			}
		}
		if sz > MaxTypeSize {
			e.err(fmt.Sprintf("compiled SPIR-V type size (%d bytes) exceeds std.gpu limit of %d bytes", sz, MaxTypeSize))
			reported = true
			return 0
		}
		sizes[tid] = sz
		done[tid] = true
		return sz
	}
	for i := range e.m.Types.List {
		tid := gpuir.TypeID(i)
		_, inLocal := e.localTypes[tid]
		_, inBuf := e.bufTypes[tid]
		if !inLocal && !inBuf {
			continue
		}
		check(tid, 0)
		if reported {
			return
		}
	}
}

func (e *emitter) allocID() uint32 {
	id := e.nextID
	e.nextID++
	return id
}

func (e *emitter) requireCap(c uint32) { e.capsSet[c] = true }
func (e *emitter) requireExt(x string) { e.extsSet[x] = true }

func (e *emitter) emitInst(dst *[]uint32, op uint16, operands ...uint32) {
	wc := 1 + len(operands)
	if wc > 0xFFFF {
		e.err(fmt.Sprintf("SPIR-V instruction (opcode %d) word count %d exceeds 16-bit limit (65535)", op, wc))
		return
	}
	*dst = append(*dst, (uint32(wc)<<16)|uint32(op))
	*dst = append(*dst, operands...)
}

func (e *emitter) decorate(target, dec uint32, args ...uint32) {
	if isTrackedDec(dec) {
		e.trackedDecCount++
	}
	ops := append([]uint32{target, dec}, args...)
	e.emitInst(&e.decs, OpDecorate, ops...)
}

func (e *emitter) memberDecorate(target, member, dec uint32, args ...uint32) {
	if isTrackedDec(dec) {
		e.trackedDecCount++
	}
	ops := append([]uint32{target, member, dec}, args...)
	e.emitInst(&e.decs, OpMemberDecorate, ops...)
}

func isTrackedDec(dec uint32) bool {
	switch dec {
	case DecBlock, DecArrayStride, DecBuiltIn, DecNonWritable, DecLocation, DecBinding, DecDescriptorSet, DecOffset:
		return true
	}
	return false
}

func encodeString(s string) []uint32 {
	// NUL-terminated UTF-8 padded to 4-byte word boundary.
	n := len(s) + 1
	words := (n + 3) / 4
	out := make([]uint32, words)
	for i := 0; i < len(s); i++ {
		out[i/4] |= uint32(s[i]) << (uint(i%4) * 8)
	}
	return out
}

// --- Type & Constant Emission ---

func (e *emitter) localType(tid gpuir.TypeID) uint32 {
	if id, ok := e.localTypes[tid]; ok {
		return id
	}
	t := e.m.Types.Get(tid)
	var id uint32
	switch t.Kind {
	case gpuir.TyVoid:
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeVoid, id)
	case gpuir.TyBool:
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeBool, id)
	case gpuir.TyI32:
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeInt, id, 32, 1)
	case gpuir.TyU32:
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeInt, id, 32, 0)
	case gpuir.TyF32:
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeFloat, id, 32)
	case gpuir.TyF16:
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeFloat, id, 16)
	case gpuir.TyRayQuery:
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeRayQueryKHR, id)
	case gpuir.TyVec:
		elem := e.localType(t.Elem)
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeVector, id, elem, t.Len)
	case gpuir.TyArray:
		elem := e.localType(t.Elem)
		lenID := e.constU32(t.Len)
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeArray, id, elem, lenID)
	case gpuir.TyStruct:
		memberIDs := make([]uint32, len(t.Fields))
		for i, f := range t.Fields {
			memberIDs[i] = e.localType(f.Type)
		}
		id = e.allocID()
		e.emitInst(&e.typesConsts, OpTypeStruct, append([]uint32{id}, memberIDs...)...)
	}
	e.typeCount++
	e.localTypes[tid] = id
	return id
}

// bufType emits a layout-decorated SPIR-V type (with explicit Offset and
// ArrayStride decorations) for Uniform and StorageBuffer memory. Scalars and
// vectors share their localType ID.
func (e *emitter) bufType(tid gpuir.TypeID) uint32 {
	if id, ok := e.bufTypes[tid]; ok {
		return id
	}
	t := e.m.Types.Get(tid)
	switch t.Kind {
	case gpuir.TyVoid, gpuir.TyBool, gpuir.TyI32, gpuir.TyU32, gpuir.TyF32, gpuir.TyF16, gpuir.TyVec:
		id := e.localType(tid)
		e.bufTypes[tid] = id
		return id
	case gpuir.TyArray:
		elem := e.bufType(t.Elem)
		lenID := e.constU32(t.Len)
		id := e.allocID()
		e.emitInst(&e.typesConsts, OpTypeArray, id, elem, lenID)
		e.decorate(id, DecArrayStride, t.Stride)
		e.typeCount++
		e.bufTypes[tid] = id
		return id
	case gpuir.TyStruct:
		memberIDs := make([]uint32, len(t.Fields))
		for i, f := range t.Fields {
			memberIDs[i] = e.bufType(f.Type)
		}
		id := e.allocID()
		e.emitInst(&e.typesConsts, OpTypeStruct, append([]uint32{id}, memberIDs...)...)
		for i, f := range t.Fields {
			e.memberDecorate(id, uint32(i), DecOffset, f.Offset)
		}
		e.typeCount++
		e.bufTypes[tid] = id
		return id
	}
	return e.localType(tid)
}

func (e *emitter) ptrType(sc, pointee uint32) uint32 {
	k := [2]uint32{sc, pointee}
	if id, ok := e.ptrTypes[k]; ok {
		return id
	}
	id := e.allocID()
	e.emitInst(&e.typesConsts, OpTypePointer, id, sc, pointee)
	e.typeCount++
	e.ptrTypes[k] = id
	return id
}

func (e *emitter) fnType(ret uint32, params []uint32) uint32 {
	key := fmt.Sprintf("%d:%v", ret, params)
	if id, ok := e.fnTypes[key]; ok {
		return id
	}
	id := e.allocID()
	ops := append([]uint32{id, ret}, params...)
	e.emitInst(&e.typesConsts, OpTypeFunction, ops...)
	e.typeCount++
	e.fnTypes[key] = id
	return id
}

func (e *emitter) samplerType() uint32 {
	if e.samplerTyID != 0 {
		return e.samplerTyID
	}
	e.samplerTyID = e.allocID()
	e.emitInst(&e.typesConsts, OpTypeSampler, e.samplerTyID)
	e.typeCount++
	return e.samplerTyID
}

func (e *emitter) accelType() uint32 {
	if e.accelTyID != 0 {
		return e.accelTyID
	}
	e.accelTyID = e.allocID()
	e.emitInst(&e.typesConsts, OpTypeAccelerationStructureKHR, e.accelTyID)
	e.typeCount++
	return e.accelTyID
}

func (e *emitter) mat4x3F32Type() uint32 {
	if e.mat4x3F32TyID != 0 {
		return e.mat4x3F32TyID
	}
	v3 := e.localType(e.m.Types.Vec(e.m.Types.F32, 3))
	e.mat4x3F32TyID = e.allocID()
	e.emitInst(&e.typesConsts, OpTypeMatrix, e.mat4x3F32TyID, v3, 4)
	e.typeCount++
	return e.mat4x3F32TyID
}

func (e *emitter) sampledImageType(imgTy uint32) uint32 {
	if id, ok := e.sampledImgType[imgTy]; ok {
		return id
	}
	id := e.allocID()
	e.emitInst(&e.typesConsts, OpTypeSampledImage, id, imgTy)
	e.typeCount++
	e.sampledImgType[imgTy] = id
	return id
}

func (e *emitter) constU32(v uint32) uint32 {
	ty := e.localType(e.m.Types.U32)
	k := [2]uint32{ty, v}
	if id, ok := e.intConsts[k]; ok {
		return id
	}
	id := e.allocID()
	e.emitInst(&e.typesConsts, OpConstant, ty, id, v)
	e.intConstCount++
	e.intConsts[k] = id
	return id
}

func (e *emitter) constI32(v int32) uint32 {
	ty := e.localType(e.m.Types.I32)
	k := [2]uint32{ty, uint32(v)}
	if id, ok := e.intConsts[k]; ok {
		return id
	}
	id := e.allocID()
	e.emitInst(&e.typesConsts, OpConstant, ty, id, uint32(v))
	e.intConstCount++
	e.intConsts[k] = id
	return id
}

func (e *emitter) constF32(bits uint32) uint32 {
	if id, ok := e.f32Consts[bits]; ok {
		return id
	}
	ty := e.localType(e.m.Types.F32)
	id := e.allocID()
	e.emitInst(&e.typesConsts, OpConstant, ty, id, bits)
	e.f32Consts[bits] = id
	return id
}

func (e *emitter) constF16(bits uint16) uint32 {
	if id, ok := e.f16Consts[bits]; ok {
		return id
	}
	ty := e.localType(e.m.Types.F16)
	id := e.allocID()
	e.emitInst(&e.typesConsts, OpConstant, ty, id, uint32(bits))
	e.f16Consts[bits] = id
	return id
}

func (e *emitter) constBool(v bool) uint32 {
	ty := e.localType(e.m.Types.Bool)
	if v {
		if e.boolTrueID == 0 {
			e.boolTrueID = e.allocID()
			e.emitInst(&e.typesConsts, OpConstantTrue, ty, e.boolTrueID)
		}
		return e.boolTrueID
	}
	if e.boolFalseID == 0 {
		e.boolFalseID = e.allocID()
		e.emitInst(&e.typesConsts, OpConstantFalse, ty, e.boolFalseID)
	}
	return e.boolFalseID
}

func (e *emitter) constNull(spvTy uint32) uint32 {
	// Never emit OpConstantNull for integer types (std/gpu/spirv.mk prefers OpConstant).
	if spvTy == e.localTypes[e.m.Types.U32] {
		return e.constU32(0)
	}
	if spvTy == e.localTypes[e.m.Types.I32] {
		return e.constI32(0)
	}
	if spvTy == e.localTypes[e.m.Types.Bool] {
		return e.constBool(false)
	}
	if spvTy == e.localTypes[e.m.Types.F32] {
		return e.constF32(0)
	}
	if id, ok := e.nullConsts[spvTy]; ok {
		return id
	}
	id := e.allocID()
	e.emitInst(&e.typesConsts, OpConstantNull, spvTy, id)
	e.nullConsts[spvTy] = id
	return id
}

func (e *emitter) addGlobalVar(sc, pointee uint32) uint32 {
	pty := e.ptrType(sc, pointee)
	vid := e.allocID()
	e.emitInst(&e.globals, OpVariable, pty, vid, sc)
	e.ifaceVars = append(e.ifaceVars, vid)
	return vid
}

// --- Global Variable Declaration ---

func (e *emitter) emitGlobals() {
	m := e.m
	tt := m.Types

	// 1. Descriptor bindings.
	for i, b := range m.Bindings {
		switch b.Kind {
		case gpuir.BindUniform, gpuir.BindDynamicUniform:
			// Uniform requires a Block-decorated struct wrapper.
			elem := tt.Get(b.ElemType)
			var blkTy uint32
			if elem.Kind == gpuir.TyStruct {
				blkTy = e.allocID()
				mids := make([]uint32, len(elem.Fields))
				for fi, f := range elem.Fields {
					mids[fi] = e.bufType(f.Type)
				}
				e.emitInst(&e.typesConsts, OpTypeStruct, append([]uint32{blkTy}, mids...)...)
				e.decorate(blkTy, DecBlock)
				for fi, f := range elem.Fields {
					e.memberDecorate(blkTy, uint32(fi), DecOffset, f.Offset)
				}
				e.typeCount++
			} else {
				blkTy = e.allocID()
				et := e.bufType(b.ElemType)
				e.emitInst(&e.typesConsts, OpTypeStruct, blkTy, et)
				e.decorate(blkTy, DecBlock)
				e.memberDecorate(blkTy, 0, DecOffset, 0)
				e.typeCount++
			}
			vid := e.addGlobalVar(SCUniform, blkTy)
			e.decorate(vid, DecDescriptorSet, b.Group)
			e.decorate(vid, DecBinding, b.Slot)
			e.bindVars[i] = vid
			e.bindBufTy[i] = blkTy

		case gpuir.BindStorageRO, gpuir.BindStorageRW:
			et := e.bufType(b.ElemType)
			rta := e.allocID()
			e.emitInst(&e.typesConsts, OpTypeRuntimeArray, rta, et)
			e.decorate(rta, DecArrayStride, b.Stride)
			e.typeCount++
			blkTy := e.allocID()
			e.emitInst(&e.typesConsts, OpTypeStruct, blkTy, rta)
			e.decorate(blkTy, DecBlock)
			e.memberDecorate(blkTy, 0, DecOffset, 0)
			if b.ReadOnly {
				e.memberDecorate(blkTy, 0, DecNonWritable)
			}
			e.typeCount++
			vid := e.addGlobalVar(SCStorageBuffer, blkTy)
			e.decorate(vid, DecDescriptorSet, b.Group)
			e.decorate(vid, DecBinding, b.Slot)
			if b.ReadOnly {
				e.decorate(vid, DecNonWritable)
			}
			e.bindVars[i] = vid
			e.bindBufTy[i] = blkTy
			e.bindElemBufTy[i] = et

		case gpuir.BindSampler, gpuir.BindCompareSampler:
			vid := e.addGlobalVar(SCUniformConstant, e.samplerType())
			e.decorate(vid, DecDescriptorSet, b.Group)
			e.decorate(vid, DecBinding, b.Slot)
			e.bindVars[i] = vid

		case gpuir.BindAccelStruct:
			vid := e.addGlobalVar(SCUniformConstant, e.accelType())
			e.decorate(vid, DecDescriptorSet, b.Group)
			e.decorate(vid, DecBinding, b.Slot)
			e.bindVars[i] = vid

		case gpuir.BindTexture:
			imgTy := e.emitImageType(b.Dim, b.SampleKind, gpuir.FmtNone, 1)
			vid := e.addGlobalVar(SCUniformConstant, imgTy)
			e.decorate(vid, DecDescriptorSet, b.Group)
			e.decorate(vid, DecBinding, b.Slot)
			e.bindVars[i] = vid
			e.bindImgTy[i] = imgTy

		case gpuir.BindStorageTexRO, gpuir.BindStorageTexRW:
			sk := b.StorageFmt.SampleKind()
			imgTy := e.emitImageType(b.Dim, sk, b.StorageFmt, 2)
			vid := e.addGlobalVar(SCUniformConstant, imgTy)
			e.decorate(vid, DecDescriptorSet, b.Group)
			e.decorate(vid, DecBinding, b.Slot)
			if b.ReadOnly {
				e.decorate(vid, DecNonWritable)
			}
			e.bindVars[i] = vid
			e.bindImgTy[i] = imgTy
		}
	}

	// 2. Push immediate block (flattened to scalar/vector members for SpvCheckPushConstant!).
	if m.Immediate != nil {
		e.collectPushLeaves(m.Immediate.Type, 0)
		mids := make([]uint32, len(e.immLeaves))
		for i := range e.immLeaves {
			e.immLeaves[i].memberIdx = uint32(i)
			e.immLeaves[i].spvType = e.localType(e.immLeaves[i].typeID)
			mids[i] = e.immLeaves[i].spvType
		}
		blkTy := e.allocID()
		e.emitInst(&e.typesConsts, OpTypeStruct, append([]uint32{blkTy}, mids...)...)
		e.decorate(blkTy, DecBlock)
		for _, leaf := range e.immLeaves {
			e.memberDecorate(blkTy, leaf.memberIdx, DecOffset, leaf.offset)
		}
		e.typeCount++
		e.immBlockTy = blkTy
		e.immVar = e.addGlobalVar(SCPushConstant, blkTy)
	}

	// 3. Workgroup shared variables (NO initializer per SPIR-V/Vulkan rules).
	for i, w := range m.Workgroups {
		if e.typeHasF16(w.Type) {
			e.requireCap(CapFloat16)
		}
		wt := e.localType(w.Type)
		e.wgVars[i] = e.addGlobalVar(SCWorkgroup, wt)
	}

	// 3.5. Module-level `gpu var` invocation-private variables (with constant initializer).
	for i, pv := range m.Privates {
		if e.typeHasF16(pv.Type) {
			e.requireCap(CapFloat16)
		}
		pt := e.localType(pv.Type)
		initID := e.emitConstExpr(pv.Init, pv.Type)
		e.privVars[i] = e.addPrivateVar(pt, initID)
	}

	// 4. Stage inputs.
	for i, in := range m.Inputs {
		spvT := e.localType(in.Type)
		vid := e.addGlobalVar(SCInput, spvT)
		if in.Builtin != gpuir.BuiltinNone {
			e.decorate(vid, DecBuiltIn, mapInputBuiltin(in.Builtin))
			if in.Builtin == gpuir.BuiltinSampleIndex {
				e.requireCap(CapSampleRateShading)
			}
			if in.Builtin == gpuir.BuiltinVertexId && e.baseVertexVar == 0 {
				e.requireCap(CapDrawParameters)
				e.baseVertexVar = e.addGlobalVar(SCInput, e.localType(tt.U32))
				e.decorate(e.baseVertexVar, DecBuiltIn, BuiltInBaseVertex)
			}
			if in.Builtin == gpuir.BuiltinInstanceId && e.baseInstanceVar == 0 {
				e.requireCap(CapDrawParameters)
				e.baseInstanceVar = e.addGlobalVar(SCInput, e.localType(tt.U32))
				e.decorate(e.baseInstanceVar, DecBuiltIn, BuiltInBaseInstance)
			}
		} else {
			e.decorate(vid, DecLocation, in.Location)
			if in.Interp == gpuir.InterpFlat {
				e.decorate(vid, DecFlat)
			} else if in.Interp == gpuir.InterpNoPerspective {
				e.decorate(vid, DecNoPerspective)
			}
		}
		e.inVars[i] = vid
	}

	// 5. Stage outputs.
	for i, out := range m.Outputs {
		spvT := e.localType(out.Type)
		vid := e.addGlobalVar(SCOutput, spvT)
		if out.Builtin != gpuir.BuiltinNone {
			e.decorate(vid, DecBuiltIn, mapOutputBuiltin(out.Builtin))
		} else {
			e.decorate(vid, DecLocation, out.Location)
			if out.Interp == gpuir.InterpFlat {
				e.decorate(vid, DecFlat)
			} else if out.Interp == gpuir.InterpNoPerspective {
				e.decorate(vid, DecNoPerspective)
			}
		}
		e.outVars[i] = vid
	}
}

func (e *emitter) collectPushLeaves(tid gpuir.TypeID, baseOff uint32) {
	t := e.m.Types.Get(tid)
	switch t.Kind {
	case gpuir.TyStruct:
		for _, f := range t.Fields {
			e.collectPushLeaves(f.Type, baseOff+f.Offset)
		}
	case gpuir.TyArray:
		for i := uint32(0); i < t.Len; i++ {
			e.collectPushLeaves(t.Elem, baseOff+i*t.Stride)
		}
	default:
		e.immLeaves = append(e.immLeaves, pushLeaf{typeID: tid, offset: baseOff})
	}
}

func (e *emitter) typeHasF16(tid gpuir.TypeID) bool {
	t := e.m.Types.Get(tid)
	switch t.Kind {
	case gpuir.TyF16:
		return true
	case gpuir.TyVec, gpuir.TyArray:
		return e.typeHasF16(t.Elem)
	case gpuir.TyStruct:
		for _, f := range t.Fields {
			if e.typeHasF16(f.Type) {
				return true
			}
		}
	}
	return false
}

func (e *emitter) emitImageType(dim gpuir.TexDim, sk gpuir.TexSampleKind, sfmt gpuir.StorageTexFmt, sampled uint32) uint32 {
	tt := e.m.Types
	var sampledTy uint32
	switch sk {
	case gpuir.SampleUint:
		sampledTy = e.localType(tt.U32)
	case gpuir.SampleSint:
		sampledTy = e.localType(tt.I32)
	default:
		sampledTy = e.localType(tt.F32)
	}
	var spvDim, arrayed, ms, depth uint32
	switch dim {
	case gpuir.Dim2D:
		spvDim = Dim2D
	case gpuir.Dim2DArray:
		spvDim, arrayed = Dim2D, 1
	case gpuir.Dim3D:
		spvDim = Dim3D
	case gpuir.DimCube:
		spvDim = DimCube
	case gpuir.DimCubeArray:
		spvDim, arrayed = DimCube, 1
		e.requireCap(CapSampledCubeArray)
	case gpuir.Dim2DMS:
		spvDim, ms = Dim2D, 1
	}
	if sk == gpuir.SampleDepth {
		depth = 1
	}
	if sfmt == gpuir.FmtRg32Float || sfmt == gpuir.FmtRg32Uint {
		e.requireCap(CapStorageImageExtendedFormats)
	}
	fmtWord := mapStorageFmt(sfmt)
	key := [7]uint32{sampledTy, spvDim, depth, arrayed, ms, sampled, fmtWord}
	if id, ok := e.imgTypes[key]; ok {
		return id
	}
	id := e.allocID()
	e.emitInst(&e.typesConsts, OpTypeImage, id, sampledTy, spvDim, depth, arrayed, ms, sampled, fmtWord)
	e.typeCount++
	e.imgTypes[key] = id
	return id
}

func mapStorageFmt(f gpuir.StorageTexFmt) uint32 {
	switch f {
	case gpuir.FmtRgba8Unorm:
		return ImgFmtRgba8
	case gpuir.FmtRgba8Snorm:
		return ImgFmtRgba8Sn
	case gpuir.FmtRgba8Uint:
		return ImgFmtRgba8ui
	case gpuir.FmtRgba8Sint:
		return ImgFmtRgba8i
	case gpuir.FmtRgba16Float:
		return ImgFmtRgba16f
	case gpuir.FmtRgba16Uint:
		return ImgFmtRgba16ui
	case gpuir.FmtRgba16Sint:
		return ImgFmtRgba16i
	case gpuir.FmtRgba32Float:
		return ImgFmtRgba32f
	case gpuir.FmtRgba32Uint:
		return ImgFmtRgba32ui
	case gpuir.FmtR32Float:
		return ImgFmtR32f
	case gpuir.FmtR32Uint:
		return ImgFmtR32ui
	case gpuir.FmtR32Sint:
		return ImgFmtR32i
	case gpuir.FmtRg32Float:
		return ImgFmtRg32f
	case gpuir.FmtRg32Uint:
		return ImgFmtRg32ui
	}
	return ImgFmtUnknown
}

func mapInputBuiltin(b gpuir.BuiltinKind) uint32 {
	switch b {
	case gpuir.BuiltinGlobalId:
		return BuiltInGlobalInvocationId
	case gpuir.BuiltinLocalId:
		return BuiltInLocalInvocationId
	case gpuir.BuiltinWorkgroupId:
		return BuiltInWorkgroupId
	case gpuir.BuiltinNumWorkgroups:
		return BuiltInNumWorkgroups
	case gpuir.BuiltinLocalIndex:
		return BuiltInLocalInvocationIndex
	case gpuir.BuiltinVertexId:
		return BuiltInVertexIndex
	case gpuir.BuiltinInstanceId:
		return BuiltInInstanceIndex
	case gpuir.BuiltinFragCoord:
		return BuiltInFragCoord
	case gpuir.BuiltinFrontFacing:
		return BuiltInFrontFacing
	case gpuir.BuiltinSampleIndex:
		return BuiltInSampleId
	}
	return 0
}

func mapOutputBuiltin(b gpuir.BuiltinKind) uint32 {
	switch b {
	case gpuir.BuiltinPosition:
		return BuiltInPosition
	case gpuir.BuiltinFragDepth:
		return BuiltInFragDepth
	}
	return 0
}
