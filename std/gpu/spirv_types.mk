// Why: the SPIR-V validator and reflector share the binary format constants,
// opcode tables, reflection records, and parser scratch structures.
//
// What: SPIR-V magic/opcode/storage-class/decoration constants, dynamic and
// stack-backed structural bounds, SpvBinding, SpvVertexInput, SpirvReflection,
// SpvTypeRec, SpvConstRec, SpvVarRec, SpvDecRec, SpvScratch, and
// word/string/opcode classification helpers.
//
// How: pure value definitions, zero-allocation little-endian word helpers, and
// a dual-backed SpvScratch that binds stack slices for zero-alloc CheckShader
// or dynamically grown HeapLists for ReflectSpirv / CheckShaderWith.

const SpirvMagic: u32 = 0x07230203
const SpirvMaxBound: u32 = 4194304
const SpirvMaxTypeDepth: int = 64
// The largest byte size a type may have; larger fails LimitExceeded.
const SpirvMaxTypeSize: int = 0xFFFFFFFF

// Dynamic validator structural caps (ReflectSpirv, Device.NewShader, CheckShaderWith).
const SpvMaxTypes: int = 32768
const SpvMaxIntConsts: int = 32768
const SpvMaxDecorations: int = 131072
const SpvMaxGlobals: int = 4096

// Stack-backed zero-alloc fast-path caps (CheckShader / CheckSpirv).
// Sized so CheckSpirv's stack frame stays under 128 KiB.
const SpvFixedMaxTypes: int = 1024
const SpvFixedTypeHashCap: int = 2048
const SpvFixedMaxIntConsts: int = 512
const SpvFixedConstHashCap: int = 1024
const SpvFixedMaxDecorations: int = 2048
const SpvFixedMaxGlobals: int = 128
const SpvFixedVarHashCap: int = 256

// SPIR-V opcodes
const SpvOpSourceContinued: u16 = 2
const SpvOpSource: u16 = 3
const SpvOpSourceExtension: u16 = 4
const SpvOpName: u16 = 5
const SpvOpMemberName: u16 = 6
const SpvOpString: u16 = 7
const SpvOpExtension: u16 = 10
const SpvOpExtInstImport: u16 = 11
const SpvOpMemoryModel: u16 = 14
const SpvOpEntryPoint: u16 = 15
const SpvOpExecutionMode: u16 = 16
const SpvOpCapability: u16 = 17
const SpvOpTypeVoid: u16 = 19
const SpvOpTypeBool: u16 = 20
const SpvOpTypeInt: u16 = 21
const SpvOpTypeFloat: u16 = 22
const SpvOpTypeVector: u16 = 23
const SpvOpTypeMatrix: u16 = 24
const SpvOpTypeImage: u16 = 25
const SpvOpTypeSampler: u16 = 26
const SpvOpTypeSampledImage: u16 = 27
const SpvOpTypeArray: u16 = 28
const SpvOpTypeRuntimeArray: u16 = 29
const SpvOpTypeStruct: u16 = 30
const SpvOpTypePointer: u16 = 32
const SpvOpConstantTrue: u16 = 41
const SpvOpConstantFalse: u16 = 42
const SpvOpConstant: u16 = 43
const SpvOpConstantComposite: u16 = 44
const SpvOpConstantNull: u16 = 46
const SpvOpSpecConstantTrue: u16 = 48
const SpvOpSpecConstantFalse: u16 = 49
const SpvOpSpecConstant: u16 = 50
const SpvOpSpecConstantComposite: u16 = 51
const SpvOpSpecConstantOp: u16 = 52
const SpvOpFunction: u16 = 54
const SpvOpFunctionEnd: u16 = 56
const SpvOpVariable: u16 = 59
const SpvOpAccessChain: u16 = 65
const SpvOpInBoundsAccessChain: u16 = 66
const SpvOpPtrAccessChain: u16 = 67
const SpvOpDecorate: u16 = 71
const SpvOpMemberDecorate: u16 = 72
const SpvOpDecorationGroup: u16 = 73
const SpvOpGroupDecorate: u16 = 74
const SpvOpGroupMemberDecorate: u16 = 75
const SpvOpModuleProcessed: u16 = 330
const SpvOpExecutionModeId: u16 = 331
const SpvOpDecorateId: u16 = 332
const SpvOpTypeRayQuery: u16 = 4472
const SpvOpConvertUToAccelerationStructure: u16 = 4447
const SpvOpTypeAccelerationStructure: u16 = 5341
const SpvOpDecorateString: u16 = 5632
const SpvOpMemberDecorateString: u16 = 5633

// Storage classes
const SpvScUniformConstant: u32 = 0
const SpvScInput: u32 = 1
const SpvScUniform: u32 = 2
const SpvScOutput: u32 = 3
const SpvScWorkgroup: u32 = 4
const SpvScPrivate: u32 = 6
const SpvScFunction: u32 = 7
const SpvScPushConstant: u32 = 9
const SpvScStorageBuffer: u32 = 12
const SpvScPhysicalStorageBuffer: u32 = 5349

// Decorations
const SpvDecBlock: u32 = 2
const SpvDecBufferBlock: u32 = 3
const SpvDecRowMajor: u32 = 4
const SpvDecColMajor: u32 = 5
const SpvDecArrayStride: u32 = 6
const SpvDecMatrixStride: u32 = 7
const SpvDecBuiltIn: u32 = 11
const SpvDecNonWritable: u32 = 24
const SpvDecLocation: u32 = 30
const SpvDecBinding: u32 = 33
const SpvDecDescriptorSet: u32 = 34
const SpvDecOffset: u32 = 35
const SpvDecCounterBuffer: u32 = 5634

// BuiltIns
const SpvBuiltInNumWorkgroups: u32 = 24

// Execution models / modes / caps
const SpvExecVertex: u32 = 0
const SpvExecFragment: u32 = 4
const SpvExecGlCompute: u32 = 5
const SpvModeLocalSize: u32 = 17
const SpvModeSignedZeroInfNanPreserve: u32 = 4461
const SpvCapSignedZeroInfNanPreserve: u32 = 4466
const SpvCapDrawParameters: u32 = 4427
const SpvCapRayQuery: u32 = 4472
const SpvCapPhysicalStorageBufferAddresses: u32 = 5347
const SpvCapFloat16: u32 = 9
const SpvCapStorageBuffer16Bit: u32 = 4433
const SpvCapUniformAndStorageBuffer16Bit: u32 = 4434
const SpvCapGroupNonUniform: u32 = 61
const SpvCapGroupNonUniformVote: u32 = 62
const SpvCapGroupNonUniformArithmetic: u32 = 63
const SpvCapGroupNonUniformBallot: u32 = 64
const SpvCapGroupNonUniformShuffle: u32 = 65
const SpvCapGroupNonUniformShuffleRelative: u32 = 66
const SpvCapGroupNonUniformClustered: u32 = 67
const SpvCapGroupNonUniformQuad: u32 = 68

const SpvBindUniform: u8 = 1
const SpvBindStorage: u8 = 2
const SpvBindTexture: u8 = 3
const SpvBindSampler: u8 = 4
const SpvBindTopLevel: u8 = 5
const SpvBindStorageTexture: u8 = 6

struct SpvBinding {
    set: u32
    binding: u32
    kind: u8
    read_only: bool
    block_size: int
    dim: ViewDimension
    multisampled: bool
    sample_class: u8
    storage_format: TextureFormat
    is_block_array: bool
    non_const_index: bool
}

struct SpvVertexInput {
    location: int
    num_class: u8
}

struct SpirvReflection {
    stage: Stage
    uses_draw_parameters: bool
    uses_num_workgroups: bool
    uses_ray_query: bool
    // It declares that infinities, NaN and signed zeros are to be kept.
    uses_inf_nan: bool
    uses_f16_arith: bool
    uses_f16_storage: bool
    uses_f16_uniform: bool
    subgroup_ops: u32
    local_x: int
    local_y: int
    local_z: int
    push_size: int
    bindings: HeapList[SpvBinding]
    inputs: HeapList[SpvVertexInput]
}

SpirvReflection.Free(self, a: &Alloc) {
    SpirvReflection(bindings, inputs, ..) := self
    bindings.Free(a)
    inputs.Free(a)
}

ReadU32Le(b: []u8, byte_off: int): u32 {
    return u32(b[byte_off]) | (u32(b[byte_off + 1]) << 8) | (u32(b[byte_off + 2]) << 16) | (u32(b[byte_off + 3]) << 24)
}

ReadWord(b: []u8, word_idx: int): u32 {
    return ReadU32Le(b, word_idx * 4)
}

// Checks NUL-terminated UTF-8-like string starting at word_idx within [word_idx, end_word).
// Returns word index right after the string, or -1 if malformed.
SpvReadStringEnd(b: []u8, word_idx: int, end_word: int): int {
    var wi := word_idx
    for wi < end_word {
        w := ReadWord(b, wi)
        b0 := w & 0xFF
        b1 := (w >> 8) & 0xFF
        b2 := (w >> 16) & 0xFF
        b3 := (w >> 24) & 0xFF
        if b0 == 0 || b1 == 0 || b2 == 0 || b3 == 0 {
            return wi + 1
        }
        wi += 1
    }
    return -1
}

SpvStringEq(b: []u8, word_idx: int, end_word: int, target: str): bool {
    tb := target.AsBytes()
    tlen := tb.Len()
    max_bytes := (end_word - word_idx) * 4
    if tlen >= max_bytes {
        return false
    }
    base := word_idx * 4
    for i in 0..tlen {
        if b[base + i] != tb[i] {
            return false
        }
    }
    return b[base + tlen] == 0
}

// Whether op gets a pointer, an image, a sampler or an acceleration structure
// from a number or a heap. No layout names what it reads then, and nothing can
// tell whether that still exists.
SpvOpLeavesBindings(op: u16): bool {
    return match op {
        // Forward pointers, and pointers to and from numbers.
        39 | 117 | 120 { true }
        // Untyped pointers and variables, and pointers into a descriptor heap.
        4417 | 4418 | 5119 | 5126 { true }
        // Acceleration structures, images and samplers from numbers.
        SpvOpConvertUToAccelerationStructure | 5391 | 5392 | 5395 | 6529 | 6530 | 6531 { true }
        _ { false }
    }
}

// Whether capability allows any instruction of SpvOpLeavesBindings, itself or
// by a capability it implies.
SpvCapabilityLeavesBindings(capability: u32): bool {
    return match capability {
        // Addresses and GenericPointer.
        4 | 38 | SpvCapPhysicalStorageBufferAddresses { true }
        // Untyped pointers, those of variable length arrays, descriptor heaps.
        4473 | 6243 | 5128 { true }
        // Bindless images and samplers.
        5390 | 6528 { true }
        _ { false }
    }
}

SpvStageToExecModel(s: Stage): u32 {
    return match s {
        .Vertex { SpvExecVertex }
        .Fragment { SpvExecFragment }
        .Compute { SpvExecGlCompute }
    }
}

SpvHasResultId(op: u16): bool {
    return match op {
        11 | 19 | 20 | 21 | 22 | 23 | 24 | 25 | 26 | 27 | 28 | 29 | 30 | 32 | 33 |
            41 | 42 | 43 | 44 | 46 | 48 | 49 | 50 | 51 | 52 | 54 | 59 | 65 | 66 | 67 |
            7 | 73 | 4472 | 5341 { true }
        _ { false }
    }
}

SpvResultIdWord(op: u16): int {
    // OpString(7), OpExtInstImport(11), OpType*, OpDecorationGroup(73) have result ID at word 1.
    // OpConstant*(41..52), OpFunction(54), OpVariable(59), OpAccessChain(65..67) have result ID at word 2.
    if SpvTypeIdWord(op) || op == 7 || op == 11 || op == 73 {
        return 1
    }
    return 2
}

SpvTypeIdWord(op: u16): bool {
    return (op >= 19 && op <= 39) || op == SpvOpTypeRayQuery || op == SpvOpTypeAccelerationStructure
}

// Per-type transitive taint & DFS state bits stored in SpvTypeRec.flags.
const SpvFlagAccel: u8 = 1
const SpvFlagOpaque: u8 = 2
const SpvFlagSampledImg: u8 = 4
const SpvFlagRayQuery: u8 = 8
const SpvFlagVisiting: u8 = 16
const SpvFlagDone: u8 = 32
const SpvFlagTaintMask: u8 = 15

// Compact preamble records stored in fixed stack slices or dynamic HeapLists.
struct SpvTypeRec {
    word_pos: int
    id: u32
    w1: u32
    w2: u32
    w3: u32
    w4: u32
    w5: u32
    w6: u32
    w7: u32
    wc: i32
    op: u16
    // Transitive type taint (SpvFlag*) computed in post-parse validation.
    flags: u8
}

struct SpvConstRec {
    val: int
    id: u32
}

struct SpvVarRec {
    id: u32
    ptr_type: u32
    sc: u32
    set: u32
    binding: u32
    location: i32
    has_set: bool
    has_binding: bool
    has_builtin: bool
    non_writable: bool
    non_const_index: bool
}

struct SpvDecRec {
    target: u32
    member: i32
    dec: u32
    val: u32
    order: u32
}

linear mut view struct SpvScratch {
    dynamic: bool
    alloc: &Alloc

    // Dynamic heap-backed tables (empty when !dynamic).
    d_types: HeapList[SpvTypeRec]
    d_type_hash: HeapList[i32]
    d_vars: HeapList[SpvVarRec]
    d_var_hash: HeapList[i32]
    d_decs: HeapList[SpvDecRec]
    d_consts: HeapList[SpvConstRec]
    d_const_hash: HeapList[i32]

    // Stack-backed fixed slices (empty when dynamic).
    f_types: mut []SpvTypeRec
    f_type_hash: mut []i32
    f_vars: mut []SpvVarRec
    f_var_hash: mut []i32
    f_decs: mut []SpvDecRec
    f_consts: mut []SpvConstRec
    f_const_hash: mut []i32

    type_count: int
    var_count: int
    dec_count: int
    const_count: int
    decs_sorted: bool
}

SpvScratch.Free(self) {
    SpvScratch(
        alloc,
        d_types,
        d_type_hash,
        d_vars,
        d_var_hash,
        d_decs,
        d_consts,
        d_const_hash,
        ..
    ) := self
    d_types.Free(alloc)
    d_type_hash.Free(alloc)
    d_vars.Free(alloc)
    d_var_hash.Free(alloc)
    d_decs.Free(alloc)
    d_consts.Free(alloc)
    d_const_hash.Free(alloc)
}
