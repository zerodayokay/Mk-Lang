// Why: the SPIR-V validator and reflector share the binary format constants,
// opcode tables, reflection records, and fixed-size parser scratch structures.
//
// What: SPIR-V magic/opcode/storage-class/decoration constants, SpvBinding,
// SpvVertexInput, SpirvReflection, SpvTypeRec, SpvVarRec, SpvDecRec,
// SpvScratch, and word/string/opcode classification helpers.
//
// How: pure value definitions and zero-allocation little-endian word helpers.

const SpirvMagic: u32 = 0x07230203
const SpirvMaxBound: u32 = 4194304
const SpirvMaxTypeDepth: int = 64
// The largest byte size a type may have; larger fails LimitExceeded.
const SpirvMaxTypeSize: int = 0xFFFFFFFF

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
const SpvOpDecorateString: u16 = 5632
const SpvOpMemberDecorateString: u16 = 5633

// Storage classes
const SpvScUniformConstant: u32 = 0
const SpvScInput: u32 = 1
const SpvScUniform: u32 = 2
const SpvScOutput: u32 = 3
const SpvScPushConstant: u32 = 9
const SpvScStorageBuffer: u32 = 12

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

// Execution models / modes / caps
const SpvExecVertex: u32 = 0
const SpvExecFragment: u32 = 4
const SpvExecGlCompute: u32 = 5
const SpvModeLocalSize: u32 = 17
const SpvCapDrawParameters: u32 = 4427

const SpvBindUniform: u8 = 1
const SpvBindStorage: u8 = 2
const SpvBindTexture: u8 = 3
const SpvBindSampler: u8 = 4

struct SpvBinding {
    set: u32
    binding: u32
    kind: u8
    read_only: bool
    block_size: int
    dim: ViewDimension
    multisampled: bool
    sample_class: u8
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

SpvStageToExecModel(s: Stage): u32 {
    return match s {
        .Vertex { SpvExecVertex }
        .Fragment { SpvExecFragment }
        .Compute { SpvExecGlCompute }
    }
}

SpvHasResultId(op: u16): bool {
    return match op {
        11 | 19 | 20 | 21 | 22 | 23 | 24 | 25 | 26 | 27 | 28 | 29 | 30 | 32 |
            41 | 42 | 43 | 44 | 46 | 48 | 49 | 50 | 51 | 52 | 54 | 59 | 65 | 66 | 67 |
            7 | 73 { true }
        _ { false }
    }
}

SpvResultIdWord(op: u16): int {
    // OpString(7), OpExtInstImport(11), OpType*(19..39), OpDecorationGroup(73) have result ID at word 1.
    // OpConstant*(41..52), OpFunction(54), OpVariable(59), OpAccessChain(65..67) have result ID at word 2.
    if (op >= 19 && op <= 39) || op == 7 || op == 11 || op == 73 {
        return 1
    }
    return 2
}

SpvTypeIdWord(op: u16): bool {
    return op >= 19 && op <= 39
}

// Compact preamble record stored in a fixed-size or heap-backed table.
const SpvHashCap: int = 512

struct SpvTypeRec {
    id: u32
    op: u16
    w1: u32
    w2: u32
    w3: u32
    w4: u32
    w5: u32
    w6: u32
    word_pos: int
    wc: int
}

struct SpvVarRec {
    id: u32
    ptr_type: u32
    sc: u32
    set: u32
    binding: u32
    has_set: bool
    has_binding: bool
    location: i32
    has_builtin: bool
    non_writable: bool
    non_const_index: bool
}

struct SpvDecRec {
    target: u32
    member: i32
    dec: u32
    val: u32
}

struct SpvScratch {
    types: [512]SpvTypeRec
    type_count: int
    type_hash: [1024]i16
    vars: [64]SpvVarRec
    var_count: int
    decs: [1024]SpvDecRec
    dec_count: int
    const_ids: [256]u32
    const_vals: [256]int
    const_count: int
    const_hash: [512]i16
}
