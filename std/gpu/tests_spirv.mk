// Why: spirv.mk parses untrusted shader bytecode and enforces binding,
// push-constant, and capability rules before reaching GPU drivers.
//
// What: tests over all 23 compiled shaders in tests_shaders.mk, hand-
// assembled valid/invalid SPIR-V modules, and hostile fuzz-style inputs.
//
// How: constructs little-endian SPIR-V word lists and asserts exact errors
// without panicking.

import std.mem

PushWord(a: &Arena, buf: mut List[u8], w: u32) {
    _ = a
    buf.Push(Trunc[u8](w & 0xFF)).Must()
    buf.Push(Trunc[u8]((w >> 8) & 0xFF)).Must()
    buf.Push(Trunc[u8]((w >> 16) & 0xFF)).Must()
    buf.Push(Trunc[u8]((w >> 24) & 0xFF)).Must()
}

PushOp(a: &Arena, buf: mut List[u8], op: u16, wc: int) {
    PushWord(a, buf, u32(op) | (Cast[u32](wc) << 16))
}

PushOp1(a: &Arena, buf: mut List[u8], op: u16, w1: u32) {
    PushOp(a, buf, op, 2)
    PushWord(a, buf, w1)
}

PushOp2(a: &Arena, buf: mut List[u8], op: u16, w1: u32, w2: u32) {
    PushOp(a, buf, op, 3)
    PushWord(a, buf, w1)
    PushWord(a, buf, w2)
}

PushOp3(a: &Arena, buf: mut List[u8], op: u16, w1: u32, w2: u32, w3: u32) {
    PushOp(a, buf, op, 4)
    PushWord(a, buf, w1)
    PushWord(a, buf, w2)
    PushWord(a, buf, w3)
}

PushOp4(a: &Arena, buf: mut List[u8], op: u16, w1: u32, w2: u32, w3: u32, w4: u32) {
    PushOp(a, buf, op, 5)
    PushWord(a, buf, w1)
    PushWord(a, buf, w2)
    PushWord(a, buf, w3)
    PushWord(a, buf, w4)
}

PushStrWords(a: &Arena, buf: mut List[u8], s: str) {
    bs := s.AsBytes()
    words := (bs.Len() + 4) / 4
    for wi in 0..words {
        var w: u32 = 0
        for b in 0..4 {
            idx := wi * 4 + b
            if idx < bs.Len() {
                w |= u32(bs[idx]) << Cast[u32](b * 8)
            }
        }
        PushWord(a, buf, w)
    }
}

PushHeader(a: &Arena, buf: mut List[u8], ver: u32, bound: u32) {
    PushWord(a, buf, SpirvMagic)
    PushWord(a, buf, ver)
    PushWord(a, buf, 0)
    PushWord(a, buf, bound)
    PushWord(a, buf, 0)
}

test "all 23 compiled DXC SPIR-V shaders pass CheckShader" (sys: &System) {
    a := sys.arena
    try {
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, TriVsSpirvZ),
                dxil: try DecodeShader(a, TriVsDxilZ),
            ),
            Stage.Vertex,
            "VsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, TriPsSpirvZ),
                dxil: try DecodeShader(a, TriPsDxilZ),
            ),
            Stage.Fragment,
            "PsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, QuadVsSpirvZ),
                dxil: try DecodeShader(a, QuadVsDxilZ),
            ),
            Stage.Vertex,
            "VsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, QuadPsSpirvZ),
                dxil: try DecodeShader(a, QuadPsDxilZ),
            ),
            Stage.Fragment,
            "PsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, TexturedQuadVsSpirvZ),
                dxil: try DecodeShader(a, TexturedQuadVsDxilZ),
            ),
            Stage.Vertex,
            "VsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, TexturedQuadPsSpirvZ),
                dxil: try DecodeShader(a, TexturedQuadPsDxilZ),
            ),
            Stage.Fragment,
            "PsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, DepthCubeVsSpirvZ),
                dxil: try DecodeShader(a, DepthCubeVsDxilZ),
            ),
            Stage.Vertex,
            "VsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, DepthCubePsSpirvZ),
                dxil: try DecodeShader(a, DepthCubePsDxilZ),
            ),
            Stage.Fragment,
            "PsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, InstancedVsSpirvZ),
                dxil: try DecodeShader(a, InstancedVsDxilZ),
            ),
            Stage.Vertex,
            "VsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, InstancedPsSpirvZ),
                dxil: try DecodeShader(a, InstancedPsDxilZ),
            ),
            Stage.Fragment,
            "PsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, BlendMsaaVsSpirvZ),
                dxil: try DecodeShader(a, BlendMsaaVsDxilZ),
            ),
            Stage.Vertex,
            "VsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, BlendMsaaPsSpirvZ),
                dxil: try DecodeShader(a, BlendMsaaPsDxilZ),
            ),
            Stage.Fragment,
            "PsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, DepthSampleVsSpirvZ),
                dxil: try DecodeShader(a, DepthSampleVsDxilZ),
            ),
            Stage.Vertex,
            "VsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, DepthSamplePsSpirvZ),
                dxil: try DecodeShader(a, DepthSamplePsDxilZ),
            ),
            Stage.Fragment,
            "PsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, DoubleCsSpirvZ),
                dxil: try DecodeShader(a, DoubleCsDxilZ),
            ),
            Stage.Compute,
            "CsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, PostInvertCsSpirvZ),
                dxil: try DecodeShader(a, PostInvertCsDxilZ),
            ),
            Stage.Compute,
            "CsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, PrefixSumCsSpirvZ),
                dxil: try DecodeShader(a, PrefixSumCsDxilZ),
            ),
            Stage.Compute,
            "CsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, PinningIdsVsSpirvZ),
                dxil: try DecodeShader(a, PinningIdsVsDxilZ),
            ),
            Stage.Vertex,
            "VsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, PinningIdsPsSpirvZ),
                dxil: try DecodeShader(a, PinningIdsPsDxilZ),
            ),
            Stage.Fragment,
            "PsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, HistogramCsSpirvZ),
                dxil: try DecodeShader(a, HistogramCsDxilZ),
            ),
            Stage.Compute,
            "CsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, BitonicSortCsSpirvZ),
                dxil: try DecodeShader(a, BitonicSortCsDxilZ),
            ),
            Stage.Compute,
            "CsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, RayQueryCsSpirvZ),
                dxil: try DecodeShader(a, RayQueryCsDxilZ),
            ),
            Stage.Compute,
            "CsMain",
        )
        CheckShader(
            ShaderCode(
                spirv: try DecodeShader(a, ShiftCsSpirvZ),
                dxil: try DecodeShader(a, ShiftCsDxilZ),
            ),
            Stage.Compute,
            "CsMain",
        )
    }
}

test "spirv hostile header, word-count 0, bounds, unterminated string, and layout order" (sys: &System) {
    a := sys.arena

    // MissingSpirv
    CheckShader(
        ShaderCode(spirv: "".AsBytes(), dxil: "".AsBytes()),
        Stage.Vertex,
        "VsMain",
    ) else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.MissingSpirv) }
            _ { Assert(false) }
        }
    }

    // Word count 0 must not loop
    var wc0 := List[u8].New(a)
    PushHeader(a, mut wc0, 0x00010600, 10)
    PushWord(a, mut wc0, u32(SpvOpCapability))
    CheckSpirv(wc0.Items(), Stage.Vertex, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.BadShader) }
            _ { Assert(false) }
        }
    }

    // Bound past cap (4,194,304)
    var bcap := List[u8].New(a)
    PushHeader(a, mut bcap, 0x00010600, 4194305)
    CheckSpirv(bcap.Items(), Stage.Vertex, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.BadShader) }
            _ { Assert(false) }
        }
    }

    // ID >= bound
    var idoob := List[u8].New(a)
    PushHeader(a, mut idoob, 0x00010600, 5)
    PushOp1(a, mut idoob, SpvOpTypeVoid, 5)
    CheckSpirv(idoob.Items(), Stage.Vertex, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.BadShader) }
            _ { Assert(false) }
        }
    }

    // Unterminated string in OpEntryPoint
    var ustr := List[u8].New(a)
    PushHeader(a, mut ustr, 0x00010600, 10)
    PushOp3(a, mut ustr, SpvOpEntryPoint, SpvExecVertex, 1, 0x41424344)
    CheckSpirv(ustr.Items(), Stage.Vertex, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.BadShader) }
            _ { Assert(false) }
        }
    }

    // Decoration after first OpFunction
    var late_dec := List[u8].New(a)
    PushHeader(a, mut late_dec, 0x00010600, 10)
    PushOp(a, mut late_dec, SpvOpEntryPoint, 5)
    PushWord(a, mut late_dec, SpvExecVertex)
    PushWord(a, mut late_dec, 1)
    PushStrWords(a, mut late_dec, "main")
    PushOp1(a, mut late_dec, SpvOpTypeVoid, 2)
    PushOp4(a, mut late_dec, SpvOpFunction, 2, 1, 0, 2)
    PushOp2(a, mut late_dec, SpvOpDecorate, 3, SpvDecBlock)
    CheckSpirv(late_dec.Items(), Stage.Vertex, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.BadShader) }
            _ { Assert(false) }
        }
    }
}

test "spirv binding convention: duplicate binding, sampled image, counter, push-constant row straddle, deep types" (sys: &System) {
    a := sys.arena

    // Duplicate (set=0, binding=0) across two variables refused.
    var dup := List[u8].New(a)
    PushHeader(a, mut dup, 0x00010600, 20)
    PushOp(a, mut dup, SpvOpEntryPoint, 5)
    PushWord(a, mut dup, SpvExecVertex)
    PushWord(a, mut dup, 1)
    PushStrWords(a, mut dup, "main")
    PushOp3(a, mut dup, SpvOpDecorate, 10, SpvDecDescriptorSet, 0)
    PushOp3(a, mut dup, SpvOpDecorate, 10, SpvDecBinding, 0)
    PushOp3(a, mut dup, SpvOpDecorate, 11, SpvDecDescriptorSet, 0)
    PushOp3(a, mut dup, SpvOpDecorate, 11, SpvDecBinding, 0)
    PushOp2(a, mut dup, SpvOpDecorate, 4, SpvDecBlock)
    PushOp2(a, mut dup, SpvOpTypeFloat, 3, 32)
    PushOp2(a, mut dup, SpvOpTypeStruct, 4, 3)
    PushOp3(a, mut dup, SpvOpTypePointer, 5, SpvScUniform, 4)
    PushOp3(a, mut dup, SpvOpVariable, 5, 10, SpvScUniform)
    PushOp3(a, mut dup, SpvOpVariable, 5, 11, SpvScUniform)
    CheckSpirv(dup.Items(), Stage.Vertex, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.ShaderMismatch) }
            _ { Assert(false) }
        }
    }

    // Combined sampler variable (UniformConstant pointing to OpTypeSampledImage) refused.
    var simp := List[u8].New(a)
    PushHeader(a, mut simp, 0x00010600, 12)
    PushOp(a, mut simp, SpvOpEntryPoint, 5)
    PushWord(a, mut simp, SpvExecFragment)
    PushWord(a, mut simp, 1)
    PushStrWords(a, mut simp, "main")
    PushOp3(a, mut simp, SpvOpDecorate, 9, SpvDecDescriptorSet, 0)
    PushOp3(a, mut simp, SpvOpDecorate, 9, SpvDecBinding, 0)
    PushOp2(a, mut simp, SpvOpTypeFloat, 2, 32)
    PushOp(a, mut simp, SpvOpTypeImage, 9)
    PushWord(a, mut simp, 3)
    PushWord(a, mut simp, 2)
    PushWord(a, mut simp, 1)
    PushWord(a, mut simp, 0)
    PushWord(a, mut simp, 0)
    PushWord(a, mut simp, 0)
    PushWord(a, mut simp, 1)
    PushWord(a, mut simp, 0)
    PushOp2(a, mut simp, SpvOpTypeSampledImage, 4, 3)
    PushOp3(a, mut simp, SpvOpTypePointer, 5, SpvScUniformConstant, 4)
    PushOp3(a, mut simp, SpvOpVariable, 5, 9, SpvScUniformConstant)
    CheckSpirv(simp.Items(), Stage.Fragment, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.ShaderMismatch) }
            _ { Assert(false) }
        }
    }

    // CounterBuffer decoration refused.
    var cnt := List[u8].New(a)
    PushHeader(a, mut cnt, 0x00010600, 10)
    PushOp(a, mut cnt, SpvOpEntryPoint, 5)
    PushWord(a, mut cnt, SpvExecGlCompute)
    PushWord(a, mut cnt, 1)
    PushStrWords(a, mut cnt, "main")
    PushOp3(a, mut cnt, SpvOpDecorate, 2, SpvDecCounterBuffer, 3)
    CheckSpirv(cnt.Items(), Stage.Compute, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.ShaderMismatch) }
            _ { Assert(false) }
        }
    }

    // Push constant member straddling 16-byte row (vec3 at offset 8 -> bytes 8..20).
    var pc := List[u8].New(a)
    PushHeader(a, mut pc, 0x00010600, 20)
    PushOp(a, mut pc, SpvOpEntryPoint, 5)
    PushWord(a, mut pc, SpvExecVertex)
    PushWord(a, mut pc, 1)
    PushStrWords(a, mut pc, "main")
    PushOp4(a, mut pc, SpvOpMemberDecorate, 4, 0, SpvDecOffset, 8)
    PushOp2(a, mut pc, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut pc, SpvOpTypeVector, 3, 2, 3)
    PushOp2(a, mut pc, SpvOpTypeStruct, 4, 3)
    PushOp3(a, mut pc, SpvOpTypePointer, 5, SpvScPushConstant, 4)
    PushOp3(a, mut pc, SpvOpVariable, 5, 6, SpvScPushConstant)
    CheckSpirv(pc.Items(), Stage.Vertex, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.ShaderMismatch) }
            _ { Assert(false) }
        }
    }

    // Deep type chain > 64 fails cleanly without stack overflow.
    var deep := List[u8].New(a)
    PushHeader(a, mut deep, 0x00010600, 200)
    PushOp(a, mut deep, SpvOpEntryPoint, 5)
    PushWord(a, mut deep, SpvExecVertex)
    PushWord(a, mut deep, 1)
    PushStrWords(a, mut deep, "main")
    PushOp2(a, mut deep, SpvOpDecorate, 75, SpvDecBlock)
    PushOp3(a, mut deep, SpvOpDecorate, 80, SpvDecDescriptorSet, 0)
    PushOp3(a, mut deep, SpvOpDecorate, 80, SpvDecBinding, 0)
    PushOp2(a, mut deep, SpvOpTypeFloat, 10, 32)
    for k in 11..76 {
        PushOp2(a, mut deep, SpvOpTypeStruct, Cast[u32](k), Cast[u32](k - 1))
    }
    PushOp3(a, mut deep, SpvOpTypePointer, 76, SpvScUniform, 75)
    PushOp3(a, mut deep, SpvOpVariable, 76, 80, SpvScUniform)
    CheckSpirv(deep.Items(), Stage.Vertex, "main") else e {
        match e {
            Invalid(misuse, ..) { Assert(misuse == Misuse.BadShader) }
            _ { Assert(false) }
        }
    }
}

// A compute module with one acceleration structure at set 0, binding 3: with
// capability declared, and as an unbounded array when array is true.
RayModule(a: &Arena, capability: u32, array: bool): List[u8] from a {
    var m := List[u8].New(a)
    PushHeader(a, mut m, 0x00010600, 20)
    PushOp1(a, mut m, SpvOpCapability, capability)
    PushOp(a, mut m, SpvOpExtension, 6)
    PushStrWords(a, mut m, "SPV_KHR_ray_query")
    PushOp(a, mut m, SpvOpEntryPoint, 5)
    PushWord(a, mut m, SpvExecGlCompute)
    PushWord(a, mut m, 1)
    PushStrWords(a, mut m, "main")
    PushOp3(a, mut m, SpvOpDecorate, 9, SpvDecDescriptorSet, 0)
    PushOp3(a, mut m, SpvOpDecorate, 9, SpvDecBinding, 3)
    PushOp1(a, mut m, SpvOpTypeAccelerationStructure, 2)
    PushOp2(a, mut m, SpvOpTypeRuntimeArray, 3, 2)
    PushOp3(a, mut m, SpvOpTypePointer, 5, SpvScUniformConstant, if array { 3 } else { 2 })
    PushOp3(a, mut m, SpvOpVariable, 5, 9, SpvScUniformConstant)
    return m
}

ExpectBadSpirv(b: []u8, want: Misuse) {
    var refused := false
    CheckSpirv(b, Stage.Compute, "main") else e {
        CheckInvalid(e, want)
        refused = true
    }
    Assert(refused)
}

test "spirv ray queries: one top level to a binding, and only with the capability" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    one := RayModule(a, SpvCapRayQuery, false)
    refl := try ReflectSpirv(h, one.Items(), Stage.Compute, "main")
    defer refl.Free(h)
    Assert(refl.uses_ray_query && refl.bindings.Len() == 1)
    b := &refl.bindings[0]
    Assert(b.set == 0 && b.binding == 3 && b.kind == SpvBindTopLevel && b.read_only)

    // Capability 1 is Shader.
    without := RayModule(a, 1, false)
    ExpectBadSpirv(without.Items(), Misuse.BadShader)
    array := RayModule(a, SpvCapRayQuery, true)
    ExpectBadSpirv(array.Items(), Misuse.ShaderMismatch)
}

// Where SplicedModule puts its extra words.
const AmongCapabilities: int = 0
const ForMemoryModel: int = 1
const AmongTypes: int = 2
const InFunction: int = 3

// A compute module that reads a top level at set 0, binding 3, with extra put
// in at place, or in place of its memory model. The second result is the word
// extra starts at. IDs 20 to 29 are free, 1 to 13 are taken: 2 is the
// acceleration structure, 4 u32, 7 a struct with a structure in it.
SplicedModule(a: &Arena, place: int, extra: []u32): (code: List[u8], at: int) from a {
    var m := List[u8].New(a)
    var at := -1
    PushHeader(a, mut m, 0x00010600, 30)
    PushOp1(a, mut m, SpvOpCapability, SpvCapRayQuery)
    if place == AmongCapabilities {
        at = PushWords(a, mut m, extra)
    }
    PushOp(a, mut m, SpvOpExtension, 6)
    PushStrWords(a, mut m, "SPV_KHR_ray_query")
    if place == ForMemoryModel {
        at = PushWords(a, mut m, extra)
    } else {
        PushOp2(a, mut m, SpvOpMemoryModel, 0, 1)
    }
    PushOp(a, mut m, SpvOpEntryPoint, 5)
    PushWord(a, mut m, SpvExecGlCompute)
    PushWord(a, mut m, 1)
    PushStrWords(a, mut m, "main")
    PushOp3(a, mut m, SpvOpDecorate, 9, SpvDecDescriptorSet, 0)
    PushOp3(a, mut m, SpvOpDecorate, 9, SpvDecBinding, 3)
    PushOp1(a, mut m, SpvOpTypeAccelerationStructure, 2)
    PushOp3(a, mut m, SpvOpTypeInt, 4, 32, 0)
    PushOp3(a, mut m, SpvOpTypePointer, 5, SpvScUniformConstant, 2)
    PushOp2(a, mut m, SpvOpTypeRuntimeArray, 6, 2)
    PushOp3(a, mut m, SpvOpTypeStruct, 7, 4, 6)
    PushOp3(a, mut m, SpvOpVariable, 5, 9, SpvScUniformConstant)
    PushOp1(a, mut m, SpvOpTypeVoid, 10)
    // OpTypeFunction.
    PushOp2(a, mut m, 33, 11, 10)
    if place == AmongTypes {
        at = PushWords(a, mut m, extra)
    }
    PushOp4(a, mut m, SpvOpFunction, 10, 1, 0, 11)
    // OpLabel, OpLoad, OpReturn.
    PushOp1(a, mut m, 248, 12)
    PushOp3(a, mut m, 61, 2, 13, 9)
    if place == InFunction {
        at = PushWords(a, mut m, extra)
    }
    PushOp(a, mut m, 253, 1)
    PushOp(a, mut m, SpvOpFunctionEnd, 1)
    return (code: m, at)
}

// Appends words and returns the index of the first.
PushWords(a: &Arena, m: mut List[u8], words: []u32): int {
    at := m.Len() / 4
    for w in words {
        PushWord(a, m, w)
    }
    return at
}

// The first word of an instruction of n words.
Op(op: u16, n: u32): u32 {
    return u32(op) | (n << 16)
}

ExpectSpliceOk(a: &Arena, place: int, extra: []u32) {
    (code, ..) := SplicedModule(a, place, extra)
    CheckSpirv(code.Items(), Stage.Compute, "main") else {
        Assert(false)
    }
}

// The module is refused at the extra instruction and nowhere else.
ExpectSpliceBad(a: &Arena, place: int, extra: []u32) {
    (code, at) := SplicedModule(a, place, extra)
    var refused := false
    CheckSpirv(code.Items(), Stage.Compute, "main") else e {
        CheckInvalidAt(e, Misuse.BadShader, at)
        refused = true
    }
    Assert(refused)
}

test "spirv bindings are the only way to memory: capabilities and memory models" (sys: &System) {
    a := sys.arena
    ExpectSpliceOk(a, AmongTypes, &[])
    // Shader, Int64 and VariablePointers stay within the bindings.
    within: [3]u32 = [1, 11, 4442]
    for fine in within {
        ExpectSpliceOk(a, AmongCapabilities, &[Op(SpvOpCapability, 2), fine])
    }
    bad: [8]u32 = [4, 38, SpvCapPhysicalStorageBufferAddresses, 4473, 5128, 5390, 6243, 6528]
    for capability in bad {
        ExpectSpliceBad(a, AmongCapabilities, &[Op(SpvOpCapability, 2), capability])
    }
    // Logical, with GLSL450 and with Vulkan.
    ExpectSpliceOk(a, ForMemoryModel, &[Op(SpvOpMemoryModel, 3), 0, 1])
    ExpectSpliceOk(a, ForMemoryModel, &[Op(SpvOpMemoryModel, 3), 0, 3])
    // Physical32, Physical64 and PhysicalStorageBuffer64.
    physical: [3]u32 = [1, 2, 5348]
    for addressing in physical {
        ExpectSpliceBad(a, ForMemoryModel, &[Op(SpvOpMemoryModel, 3), addressing, 1])
    }
    ExpectSpliceBad(a, ForMemoryModel, &[Op(SpvOpMemoryModel, 1)])
}

test "spirv bindings are the only way to memory: instructions and pointers" (sys: &System) {
    a := sys.arena
    // A structure, a pointer, an image and a sampler made from the number 13.
    made: [10]u16 = [
        SpvOpConvertUToAccelerationStructure,
        120,
        5119,
        5126,
        5391,
        5392,
        5395,
        6529,
        6530,
        6531,
    ]
    for op in made {
        ExpectSpliceBad(a, InFunction, &[Op(op, 4), 2, 20, 13])
        // OpSpecConstantOp runs an instruction before the module does.
        ExpectSpliceBad(a, AmongTypes, &[Op(SpvOpSpecConstantOp, 5), 2, 20, u32(op), 13])
    }
    // OpConvertPtrToU gives the number, OpConvertUToF and OpIAdd do not.
    ExpectSpliceBad(a, InFunction, &[Op(117, 4), 4, 20, 9])
    ExpectSpliceOk(a, InFunction, &[Op(112, 4), 4, 20, 13])
    ExpectSpliceOk(a, AmongTypes, &[Op(SpvOpSpecConstantOp, 6), 4, 20, 128, 13, 13])
    // OpTypeForwardPointer, OpTypeUntypedPointerKHR, OpUntypedVariableKHR.
    ExpectSpliceBad(a, AmongTypes, &[Op(39, 3), 20, SpvScPhysicalStorageBuffer])
    ExpectSpliceBad(a, AmongTypes, &[Op(4417, 3), 20, SpvScStorageBuffer])
    ExpectSpliceBad(a, AmongTypes, &[Op(4418, 4), 5, 20, SpvScStorageBuffer])

    // Pointers to u32 are fine in Private memory, not at a raw address.
    ExpectSpliceOk(a, AmongTypes, &[Op(SpvOpTypePointer, 4), 20, 6, 4])
    ExpectSpliceBad(
        a,
        AmongTypes,
        &[Op(SpvOpTypePointer, 4), 20, SpvScPhysicalStorageBuffer, 4],
    )
    // A structure, an array and a struct of them, in Workgroup, Private and
    // Function memory.
    holders: [3]u32 = [2, 6, 7]
    classes: [3]u32 = [4, 6, 7]
    for held in holders {
        for class in classes {
            ExpectSpliceBad(a, AmongTypes, &[Op(SpvOpTypePointer, 4), 20, class, held])
        }
        ExpectSpliceOk(
            a,
            AmongTypes,
            &[Op(SpvOpTypePointer, 4), 20, SpvScUniformConstant, held],
        )
    }
}

test "spirv bindings: a resource without a set or a binding is BadShader" (sys: &System) {
    a := sys.arena
    // Another structure like the one at binding 3, which nothing decorates.
    (code, ..) := SplicedModule(
        a,
        AmongTypes,
        &[Op(SpvOpVariable, 4), 5, 20, SpvScUniformConstant],
    )
    ExpectBadSpirv(code.Items(), Misuse.BadShader)
}

// Asks for a pipeline of the ray query kernel over entries.
ExpectRayMismatch(
    sys: &System,
    dev: mut Device,
    cs: &Shader,
    entries: []LayoutEntry,
    want_at: int,
): Error!void {
    bgl := try dev.NewBindGroupLayout(entries, "rays")
    defer bgl.Close(dev)
    pl := try dev.NewPipelineLayout(&[&bgl], 0, "rays")
    defer pl.Close(dev)
    pipe := dev.NewComputePipeline(sys.io, &pl, cs, "rays") else e {
        CheckInvalidAt(e, Misuse.ShaderMismatch, want_at)
        return
    }
    pipe.Close(dev)
    Assert(false)
}

test "spirv ray queries: a layout must name the top level where the shader reads it" (sys: &System) {
    var dev := try OpenRayStub(sys.heap)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    cs := try LoadShaderPair(
        sys.arena,
        mut dev,
        RayQueryCsSpirvZ,
        RayQueryCsDxilZ,
        Stage.Compute,
        "CsMain",
        "rays",
    )
    defer cs.Close(mut dev)
    top := LayoutEntry(
        binding: 0,
        visibility: Visibility(vertex: false, fragment: false, compute: true),
        kind: BindingKind.TopLevel,
    )
    var second := top
    second.binding = 1
    rays := StorageEntry(1, true, 256)
    hits := StorageEntry(2, false, 256)
    // A buffer for the top level, a top level for a buffer, and neither.
    try {
        ExpectRayMismatch(sys, mut dev, &cs, &[StorageEntry(0, true, 256), rays, hits], 0)
        ExpectRayMismatch(sys, mut dev, &cs, &[top, second, hits], 1)
        ExpectRayMismatch(sys, mut dev, &cs, &[rays, hits], 0)
    }
}

// Builds a valid compute SPIR-V module with `ntypes` types, `nconsts` integer
// constants, `ndecs` tracked decorations, and `nglobals` globals (mix of
// StorageBuffer bindings, Workgroup globals, and Private globals).
SpvBuildLargeValid(
    a: &Arena,
    ntypes: int,
    nconsts: int,
    ndecs: int,
    nglobals: int,
): List[u8] {
    var buf := List[u8].New(a)
    // ID layout:
    //   1: entry func
    //   2: f32, 3: u32, 4: struct{f32}, 5: ptr StorageBuffer struct{f32}
    //   6: ptr Private f32, 7: ptr Workgroup u32
    //   100 .. 100 + nconsts - 1: integer OpConstants
    //   10000 .. 10000 + (ntypes - 6) - 1: extra OpTypeStruct{f32}
    //   100000 .. 100000 + nglobals - 1: global OpVariables
    //   200000 .. : filler OpDecorate Location on unused IDs
    const_base := 100
    type_base := 10000
    var_base := 100000
    dec_base := 200000
    bound := Cast[u32](dec_base + ndecs + 64)
    PushHeader(a, mut buf, 0x00010600, bound)
    PushOp(a, mut buf, SpvOpEntryPoint, 5)
    PushWord(a, mut buf, SpvExecGlCompute)
    PushWord(a, mut buf, 1)
    PushStrWords(a, mut buf, "main")

    // Annotations section (placed in reverse target order to stress sorting).
    var dec_emitted := 0
    PushOp2(a, mut buf, SpvOpDecorate, 4, SpvDecBlock)
    dec_emitted += 1
    // First half of globals are StorageBuffer bindings (set = k / 32, binding = k % 32).
    n_bind := nglobals / 2
    var bk := n_bind - 1
    for bk >= 0 {
        vid := Cast[u32](var_base + bk)
        PushOp3(a, mut buf, SpvOpDecorate, vid, SpvDecDescriptorSet, Cast[u32](bk / 32))
        PushOp3(a, mut buf, SpvOpDecorate, vid, SpvDecBinding, Cast[u32](bk % 32))
        dec_emitted += 2
        bk -= 1
    }
    // Duplicate binding decoration with a different value on var 0: first wins!
    if n_bind > 0 {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](var_base), SpvDecBinding, 999)
        dec_emitted += 1
    }
    var dk := 0
    for dec_emitted < ndecs {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](dec_base + dk), SpvDecLocation, Cast[u32](dk))
        dk += 1
        dec_emitted += 1
    }

    // Types & constants section.
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypeInt, 3, 32, 0)
    PushOp2(a, mut buf, SpvOpTypeStruct, 4, 2)
    PushOp3(a, mut buf, SpvOpTypePointer, 5, SpvScStorageBuffer, 4)
    PushOp3(a, mut buf, SpvOpTypePointer, 6, SpvScPrivate, 2)
    PushOp3(a, mut buf, SpvOpTypePointer, 7, SpvScWorkgroup, 3)
    extra_types := if ntypes > 6 { ntypes - 6 } else { 0 }
    for ti in 0..extra_types {
        PushOp2(a, mut buf, SpvOpTypeStruct, Cast[u32](type_base + ti), 2)
    }
    for ci in 0..nconsts {
        PushOp3(a, mut buf, SpvOpConstant, 3, Cast[u32](const_base + ci), Cast[u32](ci + 1))
    }

    // Globals: StorageBuffer bindings + Private + Workgroup.
    for gi in 0..nglobals {
        vid := Cast[u32](var_base + gi)
        if gi < n_bind {
            PushOp3(a, mut buf, SpvOpVariable, 5, vid, SpvScStorageBuffer)
        } else if (gi % 2) == 0 {
            PushOp3(a, mut buf, SpvOpVariable, 6, vid, SpvScPrivate)
        } else {
            PushOp3(a, mut buf, SpvOpVariable, 7, vid, SpvScWorkgroup)
        }
    }
    return buf
}

test "spirv dynamic limits: 2000 types, 1000 int consts, 4000 decs, 256 globals pass with zero leaks" (sys: &System) {
    a := sys.arena
    m := SpvBuildLargeValid(a, 2000, 1000, 4000, 256)
    code := ShaderCode(spirv: m.Items(), dxil: b"")

    // Zero-alloc CheckShader rejects past its stack bounds with LimitExceeded.
    var stack_lim := false
    CheckShader(code, Stage.Compute, "main") else e {
        CheckInvalid(e, Misuse.LimitExceeded)
        stack_lim = true
    }
    Assert(stack_lim)

    // CheckShaderWith validates via temporary sub-arena and returns every byte.
    lim_chk := mem.Limit.New(sys.heap.Alloc(), 8388608)
    {
        var chk_ar := try Arena.NewIn(lim_chk.Alloc())
        defer chk_ar.Free()
        try CheckShaderWith(&chk_ar, code, Stage.Compute, "main")
    }
    Assert(lim_chk.Bytes() == 0)

    // ReflectSpirv reflects all 128 storage bindings (ignoring Private/Workgroup) with zero leaks.
    lim_ref := mem.Limit.New(sys.heap.Alloc(), 8388608)
    refl := try ReflectSpirv(lim_ref.Alloc(), m.Items(), Stage.Compute, "main")
    Assert(refl.bindings.Len() == 128)
    Assert(refl.bindings[0].set == 0 && refl.bindings[0].binding == 0 && refl.bindings[0].block_size == 4)
    Assert(refl.bindings[127].set == 3 && refl.bindings[127].binding == 31 && refl.bindings[127].block_size == 4)
    refl.Free(lim_ref.Alloc())
    Assert(lim_ref.Bytes() == 0)

    // Device.NewShader accepts the large shader and releases cleanly with zero leaks.
    var dev := try OpenStub(sys.heap, DefaultDeviceOptions)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    sh := try dev.NewShader(code, Stage.Compute, "main", "large_stress")
    sh.Close(mut dev)
}

test "spirv private and workgroup globals are accepted without descriptor bindings" (sys: &System) {
    a := sys.arena
    var buf := List[u8].New(a)
    PushHeader(a, mut buf, 0x00010600, 32)
    PushOp(a, mut buf, SpvOpEntryPoint, 7)
    PushWord(a, mut buf, SpvExecGlCompute)
    PushWord(a, mut buf, 1)
    PushStrWords(a, mut buf, "main")
    PushWord(a, mut buf, 10)
    PushWord(a, mut buf, 11)
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypeInt, 3, 32, 0)
    PushOp3(a, mut buf, SpvOpConstant, 3, 4, 8)
    PushOp3(a, mut buf, SpvOpTypeArray, 5, 2, 4)
    PushOp3(a, mut buf, SpvOpTypePointer, 6, SpvScPrivate, 5)
    PushOp3(a, mut buf, SpvOpTypePointer, 7, SpvScWorkgroup, 3)
    PushOp2(a, mut buf, SpvOpConstantNull, 5, 8)
    // OpVariable with StorageClass.Private (6) + initializer, and StorageClass.Workgroup (4).
    PushOp4(a, mut buf, SpvOpVariable, 6, 10, SpvScPrivate, 8)
    PushOp3(a, mut buf, SpvOpVariable, 7, 11, SpvScWorkgroup)

    code := ShaderCode(spirv: buf.Items(), dxil: b"")
    try CheckShader(code, Stage.Compute, "main")
    try CheckShaderWith(a, code, Stage.Compute, "main")

    lim := mem.Limit.New(sys.heap.Alloc(), 65536)
    refl := try ReflectSpirv(lim.Alloc(), buf.Items(), Stage.Compute, "main")
    Assert(refl.bindings.Len() == 0 && refl.inputs.Len() == 0)
    refl.Free(lim.Alloc())
    Assert(lim.Bytes() == 0)

    var dev := try OpenStub(sys.heap, DefaultDeviceOptions)
    defer {
        Assert(dev.Close(sys.io).native == 0)
    }
    sh := try dev.NewShader(code, Stage.Compute, "main", "priv_wg")
    sh.Close(mut dev)
}

ExpectReflectInvalid(a: &Alloc, b: []u8, want: Misuse) {
    r := ReflectSpirv(a, b, Stage.Compute, "main") else e {
        CheckInvalid(e, want)
        return
    }
    r.Free(a)
    Assert(false)
}

test "spirv dynamic duplicate binding past 64 globals is detected in O(1)" (sys: &System) {
    a := sys.arena
    var buf := List[u8].New(a)
    PushHeader(a, mut buf, 0x00010600, 1024)
    PushOp(a, mut buf, SpvOpEntryPoint, 5)
    PushWord(a, mut buf, SpvExecGlCompute)
    PushWord(a, mut buf, 1)
    PushStrWords(a, mut buf, "main")
    PushOp2(a, mut buf, SpvOpDecorate, 4, SpvDecBlock)
    for k in 0..200 {
        vid := Cast[u32](100 + k)
        // Variable 199 duplicates variable 150's (set, binding).
        slot := if k == 199 { 150 } else { k }
        PushOp3(a, mut buf, SpvOpDecorate, vid, SpvDecDescriptorSet, Cast[u32](slot / 32))
        PushOp3(a, mut buf, SpvOpDecorate, vid, SpvDecBinding, Cast[u32](slot % 32))
    }
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp2(a, mut buf, SpvOpTypeStruct, 4, 2)
    PushOp3(a, mut buf, SpvOpTypePointer, 5, SpvScStorageBuffer, 4)
    for k in 0..200 {
        PushOp3(a, mut buf, SpvOpVariable, 5, Cast[u32](100 + k), SpvScStorageBuffer)
    }
    lim := mem.Limit.New(sys.heap.Alloc(), 1048576)
    ExpectReflectInvalid(lim.Alloc(), buf.Items(), Misuse.ShaderMismatch)
    Assert(lim.Bytes() == 0)
}

test "spirv dynamic pathological bounds: exceeding MaxTypes, MaxIntConsts, MaxDecorations, MaxGlobals fail LimitExceeded with zero leaks" (sys: &System) {
    a := sys.arena
    lim := mem.Limit.New(sys.heap.Alloc(), 16777216)

    // 1. Exceed SpvMaxTypes (32,768) -> LimitExceeded, zero leaks.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, Cast[u32](SpvMaxTypes + 100))
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
        for k in 0..SpvMaxTypes {
            PushOp2(a, mut buf, SpvOpTypeStruct, Cast[u32](10 + k), 2)
        }
        ExpectReflectInvalid(lim.Alloc(), buf.Items(), Misuse.LimitExceeded)
        Assert(lim.Bytes() == 0)
        var chk_refused := false
        CheckShaderWith(
            a,
            ShaderCode(spirv: buf.Items(), dxil: b""),
            Stage.Compute,
            "main",
        ) else e {
            CheckInvalid(e, Misuse.LimitExceeded)
            chk_refused = true
        }
        Assert(chk_refused)
    }

    // 2. Exceed SpvMaxIntConsts (32,768) -> LimitExceeded, zero leaks.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, Cast[u32](SpvMaxIntConsts + 100))
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpTypeInt, 2, 32, 0)
        for k in 0..(SpvMaxIntConsts + 1) {
            PushOp3(a, mut buf, SpvOpConstant, 2, Cast[u32](10 + k), Cast[u32](k))
        }
        ExpectReflectInvalid(lim.Alloc(), buf.Items(), Misuse.LimitExceeded)
        Assert(lim.Bytes() == 0)
    }

    // 3. Sort exactly SpvMaxDecorations (131,072) in reverse order (O(D log D)),
    //    then verify SpvMaxDecorations + 1 fails LimitExceeded with zero leaks.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, Cast[u32](SpvMaxDecorations + 100))
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        var k := SpvMaxDecorations - 1
        for k >= 0 {
            PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](10 + k), SpvDecLocation, Cast[u32](k))
            k -= 1
        }
        PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
        ok_r := try ReflectSpirv(lim.Alloc(), buf.Items(), Stage.Compute, "main")
        ok_r.Free(lim.Alloc())
        Assert(lim.Bytes() == 0)

        var over := List[u8].New(a)
        PushHeader(a, mut over, 0x00010600, Cast[u32](SpvMaxDecorations + 100))
        PushOp(a, mut over, SpvOpEntryPoint, 5)
        PushWord(a, mut over, SpvExecGlCompute)
        PushWord(a, mut over, 1)
        PushStrWords(a, mut over, "main")
        var j := SpvMaxDecorations
        for j >= 0 {
            PushOp3(a, mut over, SpvOpDecorate, Cast[u32](10 + j), SpvDecLocation, Cast[u32](j))
            j -= 1
        }
        ExpectReflectInvalid(lim.Alloc(), over.Items(), Misuse.LimitExceeded)
        Assert(lim.Bytes() == 0)
    }

    // 4. Exceed SpvMaxGlobals (4,096) -> LimitExceeded, zero leaks.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, Cast[u32](SpvMaxGlobals + 100))
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut buf, SpvOpTypePointer, 3, SpvScPrivate, 2)
        for k in 0..(SpvMaxGlobals + 1) {
            PushOp3(a, mut buf, SpvOpVariable, 3, Cast[u32](10 + k), SpvScPrivate)
        }
        ExpectReflectInvalid(lim.Alloc(), buf.Items(), Misuse.LimitExceeded)
        Assert(lim.Bytes() == 0)
    }
}

test "spirv hardening: forward-ref acceleration structure and type cycles are BadShader" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()

    // 1. OpTypePointer Private %2 declared BEFORE OpTypeAccelerationStructure %2.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp1(a, mut buf, SpvOpCapability, SpvCapRayQuery)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpTypePointer, 5, SpvScPrivate, 2)
        PushOp1(a, mut buf, SpvOpTypeAccelerationStructure, 2)
        PushOp3(a, mut buf, SpvOpVariable, 5, 10, SpvScPrivate)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }

    // 2. Forward-ref struct holding Accel behind StorageBuffer pointer.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp1(a, mut buf, SpvOpCapability, SpvCapRayQuery)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp2(a, mut buf, SpvOpDecorate, 7, SpvDecBlock)
        PushOp3(a, mut buf, SpvOpDecorate, 10, SpvDecDescriptorSet, 0)
        PushOp3(a, mut buf, SpvOpDecorate, 10, SpvDecBinding, 0)
        PushOp2(a, mut buf, SpvOpTypeStruct, 7, 2)
        PushOp3(a, mut buf, SpvOpTypePointer, 5, SpvScStorageBuffer, 7)
        PushOp1(a, mut buf, SpvOpTypeAccelerationStructure, 2)
        PushOp3(a, mut buf, SpvOpVariable, 5, 10, SpvScStorageBuffer)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }

    // 3. Direct and mutual type cycles must fail BadShader cleanly without hanging.
    {
        var cyc := List[u8].New(a)
        PushHeader(a, mut cyc, 0x00010600, 32)
        PushOp(a, mut cyc, SpvOpEntryPoint, 5)
        PushWord(a, mut cyc, SpvExecGlCompute)
        PushWord(a, mut cyc, 1)
        PushStrWords(a, mut cyc, "main")
        PushOp2(a, mut cyc, SpvOpTypeStruct, 2, 3)
        PushOp2(a, mut cyc, SpvOpTypeStruct, 3, 2)
        ExpectBadSpirv(cyc.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, cyc.Items(), Misuse.BadShader)
    }

    // 4. Pointer-inside-struct and pointer-to-pointer smuggling an Accel handle -> BadShader.
    {
        var pis := List[u8].New(a)
        PushHeader(a, mut pis, 0x00010600, 32)
        PushOp1(a, mut pis, SpvOpCapability, SpvCapRayQuery)
        PushOp(a, mut pis, SpvOpEntryPoint, 5)
        PushWord(a, mut pis, SpvExecGlCompute)
        PushWord(a, mut pis, 1)
        PushStrWords(a, mut pis, "main")
        PushOp1(a, mut pis, SpvOpTypeAccelerationStructure, 2)
        PushOp3(a, mut pis, SpvOpTypePointer, 3, SpvScUniformConstant, 2)
        PushOp2(a, mut pis, SpvOpTypeStruct, 4, 3)
        PushOp3(a, mut pis, SpvOpTypePointer, 5, SpvScPrivate, 4)
        ExpectBadSpirv(pis.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, pis.Items(), Misuse.BadShader)

        var ptp := List[u8].New(a)
        PushHeader(a, mut ptp, 0x00010600, 32)
        PushOp1(a, mut ptp, SpvOpCapability, SpvCapRayQuery)
        PushOp(a, mut ptp, SpvOpEntryPoint, 5)
        PushWord(a, mut ptp, SpvExecGlCompute)
        PushWord(a, mut ptp, 1)
        PushStrWords(a, mut ptp, "main")
        PushOp1(a, mut ptp, SpvOpTypeAccelerationStructure, 2)
        PushOp3(a, mut ptp, SpvOpTypePointer, 3, SpvScUniformConstant, 2)
        PushOp3(a, mut ptp, SpvOpTypePointer, 5, SpvScPrivate, 3)
        ExpectBadSpirv(ptp.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, ptp.Items(), Misuse.BadShader)
    }
}

test "spirv hardening: OpVariable storage class mismatch and disallowed global storage classes are BadShader" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()

    // 1. OpTypePointer UniformConstant %2 paired with OpVariable Private -> BadShader.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp1(a, mut buf, SpvOpCapability, SpvCapRayQuery)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp1(a, mut buf, SpvOpTypeAccelerationStructure, 2)
        PushOp3(a, mut buf, SpvOpTypePointer, 5, SpvScUniformConstant, 2)
        PushOp3(a, mut buf, SpvOpVariable, 5, 10, SpvScPrivate)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }

    // 2. Non-whitelisted global storage classes (CrossWorkgroup=5, Function=7,
    //    Generic=8, AtomicCounter=10, Image=11, PhysicalStorageBuffer=5349) -> BadShader.
    bad_scs: [6]u32 = [5, SpvScFunction, 8, 10, 11, SpvScPhysicalStorageBuffer]
    for bad_sc in bad_scs {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut buf, SpvOpTypePointer, 5, bad_sc, 2)
        PushOp3(a, mut buf, SpvOpVariable, 5, 10, bad_sc)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }
}

test "spirv hardening: duplicate result IDs in types, constants, and globals are BadShader" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()

    // 1. Duplicate type ID (%2 defined as u32 then Accel).
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpTypeInt, 2, 32, 0)
        PushOp1(a, mut buf, SpvOpTypeAccelerationStructure, 2)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }

    // 2. Duplicate integer constant ID (%4 defined as 1 then 10000000).
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut buf, SpvOpConstant, 2, 4, 1)
        PushOp3(a, mut buf, SpvOpConstant, 2, 4, 10000000)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }

    // 3. Duplicate global variable ID (%10 declared twice).
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut buf, SpvOpTypePointer, 5, SpvScPrivate, 2)
        PushOp3(a, mut buf, SpvOpVariable, 5, 10, SpvScPrivate)
        PushOp3(a, mut buf, SpvOpVariable, 5, 10, SpvScPrivate)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }

    // 4. Cross-table duplicate ID (%2 used for both type and integer constant,
    //    or float constant reusing an integer constant ID).
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut buf, SpvOpConstant, 2, 2, 1)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)

        var flt_dup := List[u8].New(a)
        PushHeader(a, mut flt_dup, 0x00010600, 32)
        PushOp(a, mut flt_dup, SpvOpEntryPoint, 5)
        PushWord(a, mut flt_dup, SpvExecGlCompute)
        PushWord(a, mut flt_dup, 1)
        PushStrWords(a, mut flt_dup, "main")
        PushOp3(a, mut flt_dup, SpvOpTypeInt, 2, 32, 0)
        PushOp2(a, mut flt_dup, SpvOpTypeFloat, 3, 32)
        PushOp3(a, mut flt_dup, SpvOpConstant, 2, 4, 1)
        PushOp3(a, mut flt_dup, SpvOpConstant, 3, 4, 0x3F800000)
        ExpectBadSpirv(flt_dup.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, flt_dup.Items(), Misuse.BadShader)
    }
}

test "spirv hardening: OpDecorateId and decoration groups are rejected" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()

    // 1. OpDecorateId CounterBuffer -> ShaderMismatch.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpDecorateId, 2, SpvDecCounterBuffer, 3)
        ExpectBadSpirv(buf.Items(), Misuse.ShaderMismatch)
        ExpectReflectInvalid(h, buf.Items(), Misuse.ShaderMismatch)
    }

    // 2. OpDecorateId (non-counter), OpDecorationGroup, OpGroupDecorate, OpGroupMemberDecorate -> BadShader.
    {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        PushOp3(a, mut buf, SpvOpDecorateId, 2, 35, 3)
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }
    for gop in [SpvOpDecorationGroup, SpvOpGroupDecorate, SpvOpGroupMemberDecorate] {
        var buf := List[u8].New(a)
        PushHeader(a, mut buf, 0x00010600, 32)
        PushOp(a, mut buf, SpvOpEntryPoint, 5)
        PushWord(a, mut buf, SpvExecGlCompute)
        PushWord(a, mut buf, 1)
        PushStrWords(a, mut buf, "main")
        if gop == SpvOpDecorationGroup {
            PushOp1(a, mut buf, gop, 2)
        } else if gop == SpvOpGroupDecorate {
            PushOp2(a, mut buf, gop, 2, 3)
        } else {
            PushOp3(a, mut buf, gop, 2, 3, 0)
        }
        ExpectBadSpirv(buf.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, buf.Items(), Misuse.BadShader)
    }
}

test "spirv hardening: opaque handles, SampledImage pointers, RayQuery storage, and undefined pointees" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()

    // 1. OpTypeImage, OpTypeSampler, and OpTypeSampledImage behind Private / Workgroup / Function pointers.
    for sc in [SpvScPrivate, SpvScWorkgroup, SpvScFunction] {
        // Image in non-UniformConstant -> BadShader.
        var img_m := List[u8].New(a)
        PushHeader(a, mut img_m, 0x00010600, 32)
        PushOp(a, mut img_m, SpvOpEntryPoint, 5)
        PushWord(a, mut img_m, SpvExecGlCompute)
        PushWord(a, mut img_m, 1)
        PushStrWords(a, mut img_m, "main")
        PushOp2(a, mut img_m, SpvOpTypeFloat, 2, 32)
        PushOp(a, mut img_m, SpvOpTypeImage, 9)
        PushWord(a, mut img_m, 3)
        PushWord(a, mut img_m, 2)
        PushWord(a, mut img_m, 1)
        PushWord(a, mut img_m, 0)
        PushWord(a, mut img_m, 0)
        PushWord(a, mut img_m, 0)
        PushWord(a, mut img_m, 1)
        PushWord(a, mut img_m, 0)
        PushOp3(a, mut img_m, SpvOpTypePointer, 5, sc, 3)
        ExpectBadSpirv(img_m.Items(), Misuse.BadShader)

        // Sampler in non-UniformConstant -> BadShader.
        var smp_m := List[u8].New(a)
        PushHeader(a, mut smp_m, 0x00010600, 32)
        PushOp(a, mut smp_m, SpvOpEntryPoint, 5)
        PushWord(a, mut smp_m, SpvExecGlCompute)
        PushWord(a, mut smp_m, 1)
        PushStrWords(a, mut smp_m, "main")
        PushOp1(a, mut smp_m, SpvOpTypeSampler, 3)
        PushOp3(a, mut smp_m, SpvOpTypePointer, 5, sc, 3)
        ExpectBadSpirv(smp_m.Items(), Misuse.BadShader)

        // SampledImage behind pointer in any storage class -> ShaderMismatch.
        var si_m := List[u8].New(a)
        PushHeader(a, mut si_m, 0x00010600, 32)
        PushOp(a, mut si_m, SpvOpEntryPoint, 5)
        PushWord(a, mut si_m, SpvExecGlCompute)
        PushWord(a, mut si_m, 1)
        PushStrWords(a, mut si_m, "main")
        PushOp2(a, mut si_m, SpvOpTypeFloat, 2, 32)
        PushOp(a, mut si_m, SpvOpTypeImage, 9)
        PushWord(a, mut si_m, 3)
        PushWord(a, mut si_m, 2)
        PushWord(a, mut si_m, 1)
        PushWord(a, mut si_m, 0)
        PushWord(a, mut si_m, 0)
        PushWord(a, mut si_m, 0)
        PushWord(a, mut si_m, 1)
        PushWord(a, mut si_m, 0)
        PushOp2(a, mut si_m, SpvOpTypeSampledImage, 4, 3)
        PushOp3(a, mut si_m, SpvOpTypePointer, 5, sc, 4)
        ExpectBadSpirv(si_m.Items(), Misuse.ShaderMismatch)
    }

    // 2. OpTypeRayQuery in Workgroup or without RayQuery capability -> BadShader;
    //    in Function or Private WITH RayQuery capability -> OK.
    {
        var rq_wg := List[u8].New(a)
        PushHeader(a, mut rq_wg, 0x00010600, 32)
        PushOp1(a, mut rq_wg, SpvOpCapability, SpvCapRayQuery)
        PushOp(a, mut rq_wg, SpvOpEntryPoint, 5)
        PushWord(a, mut rq_wg, SpvExecGlCompute)
        PushWord(a, mut rq_wg, 1)
        PushStrWords(a, mut rq_wg, "main")
        PushOp1(a, mut rq_wg, SpvOpTypeRayQuery, 2)
        PushOp3(a, mut rq_wg, SpvOpTypePointer, 5, SpvScWorkgroup, 2)
        PushOp3(a, mut rq_wg, SpvOpVariable, 5, 10, SpvScWorkgroup)
        ExpectBadSpirv(rq_wg.Items(), Misuse.BadShader)

        var rq_nocap := List[u8].New(a)
        PushHeader(a, mut rq_nocap, 0x00010600, 32)
        PushOp(a, mut rq_nocap, SpvOpEntryPoint, 5)
        PushWord(a, mut rq_nocap, SpvExecGlCompute)
        PushWord(a, mut rq_nocap, 1)
        PushStrWords(a, mut rq_nocap, "main")
        PushOp1(a, mut rq_nocap, SpvOpTypeRayQuery, 2)
        PushOp3(a, mut rq_nocap, SpvOpTypePointer, 5, SpvScPrivate, 2)
        PushOp3(a, mut rq_nocap, SpvOpVariable, 5, 10, SpvScPrivate)
        ExpectBadSpirv(rq_nocap.Items(), Misuse.BadShader)

        var rq_bare := List[u8].New(a)
        PushHeader(a, mut rq_bare, 0x00010600, 32)
        PushOp(a, mut rq_bare, SpvOpEntryPoint, 5)
        PushWord(a, mut rq_bare, SpvExecGlCompute)
        PushWord(a, mut rq_bare, 1)
        PushStrWords(a, mut rq_bare, "main")
        PushOp1(a, mut rq_bare, SpvOpTypeRayQuery, 2)
        ExpectBadSpirv(rq_bare.Items(), Misuse.BadShader)

        var rq_ok := List[u8].New(a)
        PushHeader(a, mut rq_ok, 0x00010600, 32)
        PushOp1(a, mut rq_ok, SpvOpCapability, SpvCapRayQuery)
        PushOp(a, mut rq_ok, SpvOpEntryPoint, 5)
        PushWord(a, mut rq_ok, SpvExecGlCompute)
        PushWord(a, mut rq_ok, 1)
        PushStrWords(a, mut rq_ok, "main")
        PushOp1(a, mut rq_ok, SpvOpTypeRayQuery, 2)
        PushOp3(a, mut rq_ok, SpvOpTypePointer, 5, SpvScPrivate, 2)
        PushOp3(a, mut rq_ok, SpvOpTypePointer, 6, SpvScFunction, 2)
        PushOp3(a, mut rq_ok, SpvOpVariable, 5, 10, SpvScPrivate)
        try CheckSpirv(rq_ok.Items(), Stage.Compute, "main")
        r := try ReflectSpirv(h, rq_ok.Items(), Stage.Compute, "main")
        Assert(r.uses_ray_query && r.bindings.Len() == 0)
        r.Free(h)
    }

    // 3. Undefined pointee on Private / Workgroup -> BadShader.
    {
        var undef := List[u8].New(a)
        PushHeader(a, mut undef, 0x00010600, 32)
        PushOp(a, mut undef, SpvOpEntryPoint, 5)
        PushWord(a, mut undef, SpvExecGlCompute)
        PushWord(a, mut undef, 1)
        PushStrWords(a, mut undef, "main")
        PushOp3(a, mut undef, SpvOpTypePointer, 5, SpvScPrivate, 20)
        PushOp3(a, mut undef, SpvOpVariable, 5, 10, SpvScPrivate)
        ExpectBadSpirv(undef.Items(), Misuse.BadShader)
        ExpectReflectInvalid(h, undef.Items(), Misuse.BadShader)
    }
}

test "spirv hardening: MatrixStride accounts for full matrix span and overflow in push constants and buffer blocks" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()

    // 1. Push-constant mat4x4 with MatrixStride 64 -> (4-1)*64 + 16 = 208 bytes (not 64!).
    {
        var pc := List[u8].New(a)
        PushHeader(a, mut pc, 0x00010600, 32)
        PushOp(a, mut pc, SpvOpEntryPoint, 5)
        PushWord(a, mut pc, SpvExecGlCompute)
        PushWord(a, mut pc, 1)
        PushStrWords(a, mut pc, "main")
        PushOp2(a, mut pc, SpvOpDecorate, 5, SpvDecBlock)
        PushOp4(a, mut pc, SpvOpMemberDecorate, 5, 0, SpvDecOffset, 0)
        PushOp4(a, mut pc, SpvOpMemberDecorate, 5, 0, SpvDecMatrixStride, 64)
        PushOp2(a, mut pc, SpvOpTypeFloat, 2, 32)
        PushOp3(a, mut pc, SpvOpTypeVector, 3, 2, 4)
        PushOp3(a, mut pc, SpvOpTypeMatrix, 4, 3, 4)
        PushOp2(a, mut pc, SpvOpTypeStruct, 5, 4)
        PushOp3(a, mut pc, SpvOpTypePointer, 6, SpvScPushConstant, 5)
        PushOp3(a, mut pc, SpvOpVariable, 6, 7, SpvScPushConstant)
        r := try ReflectSpirv(h, pc.Items(), Stage.Compute, "main")
        Assert(r.push_size == 208)
        r.Free(h)
    }

    // 2. Push-constant mat4x4 with overflowing MatrixStride 0x80000000 -> LimitExceeded.
    {
        var pc_ov := List[u8].New(a)
        PushHeader(a, mut pc_ov, 0x00010600, 32)
        PushOp(a, mut pc_ov, SpvOpEntryPoint, 5)
        PushWord(a, mut pc_ov, SpvExecGlCompute)
        PushWord(a, mut pc_ov, 1)
        PushStrWords(a, mut pc_ov, "main")
        PushOp2(a, mut pc_ov, SpvOpDecorate, 5, SpvDecBlock)
        PushOp4(a, mut pc_ov, SpvOpMemberDecorate, 5, 0, SpvDecOffset, 0)
        PushOp4(a, mut pc_ov, SpvOpMemberDecorate, 5, 0, SpvDecMatrixStride, 0x80000000)
        PushOp2(a, mut pc_ov, SpvOpTypeFloat, 2, 32)
        PushOp3(a, mut pc_ov, SpvOpTypeVector, 3, 2, 4)
        PushOp3(a, mut pc_ov, SpvOpTypeMatrix, 4, 3, 4)
        PushOp2(a, mut pc_ov, SpvOpTypeStruct, 5, 4)
        PushOp3(a, mut pc_ov, SpvOpTypePointer, 6, SpvScPushConstant, 5)
        PushOp3(a, mut pc_ov, SpvOpVariable, 6, 7, SpvScPushConstant)
        ExpectBadSpirv(pc_ov.Items(), Misuse.LimitExceeded)
        ExpectReflectInvalid(h, pc_ov.Items(), Misuse.LimitExceeded)
    }

    // 3. StorageBuffer struct mat4x4 with MatrixStride 64 -> block_size == 208 (not 64!),
    //    and overflowing MatrixStride 0x80000000 -> LimitExceeded.
    {
        var sb := List[u8].New(a)
        PushHeader(a, mut sb, 0x00010600, 32)
        PushOp(a, mut sb, SpvOpEntryPoint, 5)
        PushWord(a, mut sb, SpvExecGlCompute)
        PushWord(a, mut sb, 1)
        PushStrWords(a, mut sb, "main")
        PushOp2(a, mut sb, SpvOpDecorate, 5, SpvDecBlock)
        PushOp3(a, mut sb, SpvOpDecorate, 7, SpvDecDescriptorSet, 0)
        PushOp3(a, mut sb, SpvOpDecorate, 7, SpvDecBinding, 0)
        PushOp4(a, mut sb, SpvOpMemberDecorate, 5, 0, SpvDecOffset, 0)
        PushOp4(a, mut sb, SpvOpMemberDecorate, 5, 0, SpvDecMatrixStride, 64)
        PushOp2(a, mut sb, SpvOpTypeFloat, 2, 32)
        PushOp3(a, mut sb, SpvOpTypeVector, 3, 2, 4)
        PushOp3(a, mut sb, SpvOpTypeMatrix, 4, 3, 4)
        PushOp2(a, mut sb, SpvOpTypeStruct, 5, 4)
        PushOp3(a, mut sb, SpvOpTypePointer, 6, SpvScStorageBuffer, 5)
        PushOp3(a, mut sb, SpvOpVariable, 6, 7, SpvScStorageBuffer)
        r := try ReflectSpirv(h, sb.Items(), Stage.Compute, "main")
        Assert(r.bindings.Len() == 1 && r.bindings[0].block_size == 208)
        r.Free(h)

        var sb_ov := List[u8].New(a)
        PushHeader(a, mut sb_ov, 0x00010600, 32)
        PushOp(a, mut sb_ov, SpvOpEntryPoint, 5)
        PushWord(a, mut sb_ov, SpvExecGlCompute)
        PushWord(a, mut sb_ov, 1)
        PushStrWords(a, mut sb_ov, "main")
        PushOp2(a, mut sb_ov, SpvOpDecorate, 5, SpvDecBlock)
        PushOp3(a, mut sb_ov, SpvOpDecorate, 7, SpvDecDescriptorSet, 0)
        PushOp3(a, mut sb_ov, SpvOpDecorate, 7, SpvDecBinding, 0)
        PushOp4(a, mut sb_ov, SpvOpMemberDecorate, 5, 0, SpvDecOffset, 0)
        PushOp4(a, mut sb_ov, SpvOpMemberDecorate, 5, 0, SpvDecMatrixStride, 0x80000000)
        PushOp2(a, mut sb_ov, SpvOpTypeFloat, 2, 32)
        PushOp3(a, mut sb_ov, SpvOpTypeVector, 3, 2, 4)
        PushOp3(a, mut sb_ov, SpvOpTypeMatrix, 4, 3, 4)
        PushOp2(a, mut sb_ov, SpvOpTypeStruct, 5, 4)
        PushOp3(a, mut sb_ov, SpvOpTypePointer, 6, SpvScStorageBuffer, 5)
        PushOp3(a, mut sb_ov, SpvOpVariable, 6, 7, SpvScStorageBuffer)
        ExpectBadSpirv(sb_ov.Items(), Misuse.LimitExceeded)
        ExpectReflectInvalid(h, sb_ov.Items(), Misuse.LimitExceeded)
    }

    // 4. RowMajor non-square matrix (2 cols of vec4 -> 4 rows of 8 bytes, MatrixStride 16):
    //    exact span is (4-1)*16 + 8 = 56 bytes in both storage blocks and push constants,
    //    and RowMajor 4 cols of vec2 (2 rows of 16 bytes) at offset 8 straddles -> ShaderMismatch.
    {
        var rm_sb := List[u8].New(a)
        PushHeader(a, mut rm_sb, 0x00010600, 32)
        PushOp(a, mut rm_sb, SpvOpEntryPoint, 5)
        PushWord(a, mut rm_sb, SpvExecGlCompute)
        PushWord(a, mut rm_sb, 1)
        PushStrWords(a, mut rm_sb, "main")
        PushOp2(a, mut rm_sb, SpvOpDecorate, 5, SpvDecBlock)
        PushOp3(a, mut rm_sb, SpvOpDecorate, 7, SpvDecDescriptorSet, 0)
        PushOp3(a, mut rm_sb, SpvOpDecorate, 7, SpvDecBinding, 0)
        PushOp4(a, mut rm_sb, SpvOpMemberDecorate, 5, 0, SpvDecOffset, 0)
        PushOp3(a, mut rm_sb, SpvOpMemberDecorate, 5, 0, SpvDecRowMajor)
        PushOp4(a, mut rm_sb, SpvOpMemberDecorate, 5, 0, SpvDecMatrixStride, 16)
        PushOp2(a, mut rm_sb, SpvOpTypeFloat, 2, 32)
        PushOp3(a, mut rm_sb, SpvOpTypeVector, 3, 2, 4)
        PushOp3(a, mut rm_sb, SpvOpTypeMatrix, 4, 3, 2)
        PushOp2(a, mut rm_sb, SpvOpTypeStruct, 5, 4)
        PushOp3(a, mut rm_sb, SpvOpTypePointer, 6, SpvScStorageBuffer, 5)
        PushOp3(a, mut rm_sb, SpvOpVariable, 6, 7, SpvScStorageBuffer)
        r := try ReflectSpirv(h, rm_sb.Items(), Stage.Compute, "main")
        Assert(r.bindings.Len() == 1 && r.bindings[0].block_size == 56)
        r.Free(h)

        var rm_pc := List[u8].New(a)
        PushHeader(a, mut rm_pc, 0x00010600, 32)
        PushOp(a, mut rm_pc, SpvOpEntryPoint, 5)
        PushWord(a, mut rm_pc, SpvExecGlCompute)
        PushWord(a, mut rm_pc, 1)
        PushStrWords(a, mut rm_pc, "main")
        PushOp2(a, mut rm_pc, SpvOpDecorate, 5, SpvDecBlock)
        PushOp4(a, mut rm_pc, SpvOpMemberDecorate, 5, 0, SpvDecOffset, 0)
        PushOp3(a, mut rm_pc, SpvOpMemberDecorate, 5, 0, SpvDecRowMajor)
        PushOp4(a, mut rm_pc, SpvOpMemberDecorate, 5, 0, SpvDecMatrixStride, 16)
        PushOp2(a, mut rm_pc, SpvOpTypeFloat, 2, 32)
        PushOp3(a, mut rm_pc, SpvOpTypeVector, 3, 2, 4)
        PushOp3(a, mut rm_pc, SpvOpTypeMatrix, 4, 3, 2)
        PushOp2(a, mut rm_pc, SpvOpTypeStruct, 5, 4)
        PushOp3(a, mut rm_pc, SpvOpTypePointer, 6, SpvScPushConstant, 5)
        PushOp3(a, mut rm_pc, SpvOpVariable, 6, 7, SpvScPushConstant)
        r2 := try ReflectSpirv(h, rm_pc.Items(), Stage.Compute, "main")
        Assert(r2.push_size == 56)
        r2.Free(h)

        var rm_straddle := List[u8].New(a)
        PushHeader(a, mut rm_straddle, 0x00010600, 32)
        PushOp(a, mut rm_straddle, SpvOpEntryPoint, 5)
        PushWord(a, mut rm_straddle, SpvExecGlCompute)
        PushWord(a, mut rm_straddle, 1)
        PushStrWords(a, mut rm_straddle, "main")
        PushOp2(a, mut rm_straddle, SpvOpDecorate, 5, SpvDecBlock)
        PushOp4(a, mut rm_straddle, SpvOpMemberDecorate, 5, 0, SpvDecOffset, 8)
        PushOp3(a, mut rm_straddle, SpvOpMemberDecorate, 5, 0, SpvDecRowMajor)
        PushOp4(a, mut rm_straddle, SpvOpMemberDecorate, 5, 0, SpvDecMatrixStride, 16)
        PushOp2(a, mut rm_straddle, SpvOpTypeFloat, 2, 32)
        PushOp3(a, mut rm_straddle, SpvOpTypeVector, 3, 2, 2)
        PushOp3(a, mut rm_straddle, SpvOpTypeMatrix, 4, 3, 4)
        PushOp2(a, mut rm_straddle, SpvOpTypeStruct, 5, 4)
        PushOp3(a, mut rm_straddle, SpvOpTypePointer, 6, SpvScPushConstant, 5)
        PushOp3(a, mut rm_straddle, SpvOpVariable, 6, 7, SpvScPushConstant)
        ExpectBadSpirv(rm_straddle.Items(), Misuse.ShaderMismatch)
    }
}

test "spirv hardening: uses_num_workgroups requires an actual compute Input variable or block member" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()

    // 1. False positives: BuiltIn 24 on unused ID, Private var, Output var, and StorageBuffer struct member.
    {
        var fp := List[u8].New(a)
        PushHeader(a, mut fp, 0x00010600, 32)
        PushOp(a, mut fp, SpvOpEntryPoint, 5)
        PushWord(a, mut fp, SpvExecGlCompute)
        PushWord(a, mut fp, 1)
        PushStrWords(a, mut fp, "main")
        PushOp3(a, mut fp, SpvOpDecorate, 25, SpvDecBuiltIn, SpvBuiltInNumWorkgroups)
        PushOp3(a, mut fp, SpvOpDecorate, 10, SpvDecBuiltIn, SpvBuiltInNumWorkgroups)
        PushOp3(a, mut fp, SpvOpDecorate, 11, SpvDecBuiltIn, SpvBuiltInNumWorkgroups)
        PushOp2(a, mut fp, SpvOpDecorate, 4, SpvDecBlock)
        PushOp4(a, mut fp, SpvOpMemberDecorate, 4, 0, SpvDecBuiltIn, SpvBuiltInNumWorkgroups)
        PushOp3(a, mut fp, SpvOpDecorate, 12, SpvDecDescriptorSet, 0)
        PushOp3(a, mut fp, SpvOpDecorate, 12, SpvDecBinding, 0)
        PushOp3(a, mut fp, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut fp, SpvOpTypeVector, 3, 2, 3)
        PushOp2(a, mut fp, SpvOpTypeStruct, 4, 3)
        PushOp3(a, mut fp, SpvOpTypePointer, 5, SpvScPrivate, 3)
        PushOp3(a, mut fp, SpvOpTypePointer, 6, SpvScOutput, 3)
        PushOp3(a, mut fp, SpvOpTypePointer, 7, SpvScStorageBuffer, 4)
        PushOp3(a, mut fp, SpvOpVariable, 5, 10, SpvScPrivate)
        PushOp3(a, mut fp, SpvOpVariable, 6, 11, SpvScOutput)
        PushOp3(a, mut fp, SpvOpVariable, 7, 12, SpvScStorageBuffer)
        r := try ReflectSpirv(h, fp.Items(), Stage.Compute, "main")
        Assert(!r.uses_num_workgroups)
        r.Free(h)
    }

    // 2. False positive on Vertex stage Input decorated with BuiltIn 24.
    {
        var vs := List[u8].New(a)
        PushHeader(a, mut vs, 0x00010600, 32)
        PushOp(a, mut vs, SpvOpEntryPoint, 5)
        PushWord(a, mut vs, SpvExecVertex)
        PushWord(a, mut vs, 1)
        PushStrWords(a, mut vs, "main")
        PushOp3(a, mut vs, SpvOpDecorate, 10, SpvDecBuiltIn, SpvBuiltInNumWorkgroups)
        PushOp3(a, mut vs, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut vs, SpvOpTypeVector, 3, 2, 3)
        PushOp3(a, mut vs, SpvOpTypePointer, 5, SpvScInput, 3)
        PushOp3(a, mut vs, SpvOpVariable, 5, 10, SpvScInput)
        r := try ReflectSpirv(h, vs.Items(), Stage.Vertex, "main")
        Assert(!r.uses_num_workgroups)
        r.Free(h)
    }

    // 3. True positive: direct OpDecorate BuiltIn 24 on compute Input OpVariable.
    {
        var ok1 := List[u8].New(a)
        PushHeader(a, mut ok1, 0x00010600, 32)
        PushOp(a, mut ok1, SpvOpEntryPoint, 5)
        PushWord(a, mut ok1, SpvExecGlCompute)
        PushWord(a, mut ok1, 1)
        PushStrWords(a, mut ok1, "main")
        PushOp3(a, mut ok1, SpvOpDecorate, 10, SpvDecBuiltIn, SpvBuiltInNumWorkgroups)
        PushOp3(a, mut ok1, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut ok1, SpvOpTypeVector, 3, 2, 3)
        PushOp3(a, mut ok1, SpvOpTypePointer, 5, SpvScInput, 3)
        PushOp3(a, mut ok1, SpvOpVariable, 5, 10, SpvScInput)
        r := try ReflectSpirv(h, ok1.Items(), Stage.Compute, "main")
        Assert(r.uses_num_workgroups)
        r.Free(h)
    }

    // 4. True positive: OpMemberDecorate BuiltIn 24 on compute Input block struct member.
    {
        var ok2 := List[u8].New(a)
        PushHeader(a, mut ok2, 0x00010600, 32)
        PushOp(a, mut ok2, SpvOpEntryPoint, 5)
        PushWord(a, mut ok2, SpvExecGlCompute)
        PushWord(a, mut ok2, 1)
        PushStrWords(a, mut ok2, "main")
        PushOp2(a, mut ok2, SpvOpDecorate, 4, SpvDecBlock)
        PushOp4(a, mut ok2, SpvOpMemberDecorate, 4, 0, SpvDecBuiltIn, SpvBuiltInNumWorkgroups)
        PushOp3(a, mut ok2, SpvOpTypeInt, 2, 32, 0)
        PushOp3(a, mut ok2, SpvOpTypeVector, 3, 2, 3)
        PushOp2(a, mut ok2, SpvOpTypeStruct, 4, 3)
        PushOp3(a, mut ok2, SpvOpTypePointer, 5, SpvScInput, 4)
        PushOp3(a, mut ok2, SpvOpVariable, 5, 10, SpvScInput)
        r := try ReflectSpirv(h, ok2.Items(), Stage.Compute, "main")
        Assert(r.uses_num_workgroups)
        r.Free(h)
    }
}
