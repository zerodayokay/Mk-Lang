// Why: the SPIR-V reader takes untrusted modules, so a hostile type, a flood
// of decorations or constants must end in an error, never a panic, a hang or
// a silently dropped fact.
//
// What: crafted modules whose type sizes overflow 64-bit arithmetic through
// arrays, vectors, matrices, struct offsets and push constants; the 4 GiB
// type-size boundary; the fixed stack caps (CheckSpirv) and dynamic caps
// (ReflectSpirv / CheckShaderWith) on decorations, integer constants, types,
// and globals; and a doubling struct chain whose naive walk is exponential.
//
// How: builds little-endian word lists with the Push* helpers of
// tests_spirv.mk and asserts the exact Misuse (or none) from CheckSpirv and
// ReflectSpirv. Each overflow site has its own test block, since a panic ends
// the whole test process.

// One module shape: a block (or push-constant) struct whose single member is
// `levels` nested arrays of f32, optionally wrapped in a vector or matrix.
struct SpvLimShape {
    stride: u32
    len: u32
    levels: int
    wrap: u16
    wrap_n: u32
    off: u32
    tail: int
}

const SpvLimUniform: int = 0
const SpvLimStorage: int = 1
const SpvLimPush: int = 2

SpvLimStart(a: &Arena, buf: mut List[u8], bound: u32) {
    PushHeader(a, buf, 0x00010600, bound)
    PushOp(a, buf, SpvOpEntryPoint, 5)
    PushWord(a, buf, SpvExecGlCompute)
    PushWord(a, buf, 1)
    PushStrWords(a, buf, "main")
}

SpvLimBlockDecs(a: &Arena, buf: mut List[u8]) {
    PushOp2(a, buf, SpvOpDecorate, 90, SpvDecBlock)
    PushOp3(a, buf, SpvOpDecorate, 99, SpvDecDescriptorSet, 0)
    PushOp3(a, buf, SpvOpDecorate, 99, SpvDecBinding, 0)
}

SpvLimTail(a: &Arena, buf: mut List[u8], member: u32, tail: int) {
    if tail == SpvLimPush {
        PushOp2(a, buf, SpvOpTypeStruct, 92, member)
        PushOp3(a, buf, SpvOpTypePointer, 93, SpvScPushConstant, 92)
        PushOp3(a, buf, SpvOpVariable, 93, 98, SpvScPushConstant)
        return
    }
    sc := if tail == SpvLimStorage { SpvScStorageBuffer } else { SpvScUniform }
    PushOp2(a, buf, SpvOpTypeStruct, 90, member)
    PushOp3(a, buf, SpvOpTypePointer, 91, sc, 90)
    PushOp3(a, buf, SpvOpVariable, 91, 99, sc)
}

SpvLimBuild(a: &Arena, sh: SpvLimShape): List[u8] {
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 200)
    if sh.tail != SpvLimPush {
        SpvLimBlockDecs(a, mut buf)
    }
    if sh.stride != 0 {
        for k in 0..sh.levels {
            PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](10 + k), SpvDecArrayStride, sh.stride)
        }
    }
    if sh.off != 0 {
        st: u32 = if sh.tail == SpvLimPush { 92 } else { 90 }
        PushOp4(a, mut buf, SpvOpMemberDecorate, st, 0, SpvDecOffset, sh.off)
    }
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypeInt, 3, 32, 0)
    PushOp3(a, mut buf, SpvOpConstant, 3, 4, sh.len)
    var top: u32 = 2
    for k in 0..sh.levels {
        id := Cast[u32](10 + k)
        PushOp3(a, mut buf, SpvOpTypeArray, id, top, 4)
        top = id
    }
    if sh.wrap != 0 {
        PushOp3(a, mut buf, sh.wrap, 40, top, sh.wrap_n)
        top = 40
    }
    SpvLimTail(a, mut buf, top, sh.tail)
    return buf
}

SpvLimShapeOf(stride: u32, len: u32, levels: int, tail: int): SpvLimShape {
    return SpvLimShape(stride, len, levels, wrap: 0, wrap_n: 0, off: 0, tail)
}

// The Misuse CheckSpirv reports for b, or none when it accepts b.
SpvLimCheck(b: []u8): ?Misuse {
    CheckSpirv(b, Stage.Compute, "main") else e {
        match e {
            Invalid(misuse, ..) { return some(misuse) }
            _ { Panic("CheckSpirv failed with a non-Invalid error") }
        }
    }
    return none
}

// The Misuse ReflectSpirv reports for b, or none when it accepts b.
SpvLimReflect(a: &Alloc, b: []u8): ?Misuse {
    r := ReflectSpirv(a, b, Stage.Compute, "main") else e {
        match e {
            Invalid(misuse, ..) { return some(misuse) }
            _ { Panic("ReflectSpirv failed with a non-Invalid error") }
        }
    }
    r.Free(a)
    return none
}

SpvLimIs(m: ?Misuse, want: Misuse): bool {
    return match m {
        some(x) { x == want }
        none { false }
    }
}

SpvLimIsLimit(m: ?Misuse): bool {
    return SpvLimIs(m, Misuse.LimitExceeded)
}

test "spirv type size: array stride times length past 64 bits is LimitExceeded" (sys: &System) {
    b := SpvLimBuild(sys.arena, SpvLimShapeOf(0xFFFFFFFF, 0xFFFFFFFF, 1, SpvLimUniform))
    Assert(SpvLimIsLimit(SpvLimCheck(b.Items())))
}

test "spirv type size: nested arrays without stride past 64 bits is LimitExceeded" (sys: &System) {
    b := SpvLimBuild(sys.arena, SpvLimShapeOf(0, 65536, 4, SpvLimStorage))
    Assert(SpvLimIsLimit(SpvLimCheck(b.Items())))
}

test "spirv type size: vector of a 2^62-byte array is LimitExceeded" (sys: &System) {
    var sh := SpvLimShapeOf(0x80000000, 0x80000000, 1, SpvLimUniform)
    sh.wrap = SpvOpTypeVector
    sh.wrap_n = 2
    b := SpvLimBuild(sys.arena, sh)
    Assert(SpvLimIsLimit(SpvLimCheck(b.Items())))
}

test "spirv type size: matrix of 2^62-byte columns is LimitExceeded" (sys: &System) {
    var sh := SpvLimShapeOf(0x80000000, 0x80000000, 1, SpvLimStorage)
    sh.wrap = SpvOpTypeMatrix
    sh.wrap_n = 2
    b := SpvLimBuild(sys.arena, sh)
    Assert(SpvLimIsLimit(SpvLimCheck(b.Items())))
}

test "spirv type size: struct member offset plus size past 64 bits is LimitExceeded" (sys: &System) {
    var sh := SpvLimShapeOf(0x80000000, 0xFFFFFFFF, 1, SpvLimUniform)
    sh.off = 0xFFFFFFFF
    b := SpvLimBuild(sys.arena, sh)
    Assert(SpvLimIsLimit(SpvLimCheck(b.Items())))
}

test "spirv type size: push-constant vector of a 2^62-byte array is LimitExceeded" (sys: &System) {
    var sh := SpvLimShapeOf(0x80000000, 0x80000000, 1, SpvLimPush)
    sh.wrap = SpvOpTypeVector
    sh.wrap_n = 2
    b := SpvLimBuild(sys.arena, sh)
    Assert(SpvLimIsLimit(SpvLimCheck(b.Items())))
}

test "spirv type size: push-constant matrix of 2^62-byte columns is LimitExceeded" (sys: &System) {
    var sh := SpvLimShapeOf(0x80000000, 0x80000000, 1, SpvLimPush)
    sh.wrap = SpvOpTypeMatrix
    sh.wrap_n = 2
    b := SpvLimBuild(sys.arena, sh)
    Assert(SpvLimIsLimit(SpvLimCheck(b.Items())))
}

test "spirv type size: ReflectSpirv reports an overflowing block as LimitExceeded" (sys: &System) {
    b := SpvLimBuild(sys.arena, SpvLimShapeOf(0xFFFFFFFF, 0xFFFFFFFF, 1, SpvLimStorage))
    Assert(SpvLimIsLimit(SpvLimReflect(sys.heap.Alloc(), b.Items())))
}

test "spirv type size: the 4 GiB boundary and ordinary sizes" (sys: &System) {
    a := sys.arena
    // Exactly 2^32 - 1 bytes is the largest size a type may have.
    Assert(SpvLimCheck(SpvLimBuild(
        a,
        SpvLimShapeOf(0xFFFFFFFF, 1, 1, SpvLimUniform),
    ).Items()).IsNone())
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimBuild(
        a,
        SpvLimShapeOf(0x80000000, 2, 1, SpvLimUniform),
    ).Items())))
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimBuild(
        a,
        SpvLimShapeOf(0x80000000, 2, 1, SpvLimStorage),
    ).Items())))
    // Implicit strides: f32[65536][65536] is 2^34 bytes.
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimBuild(
        a,
        SpvLimShapeOf(0, 65536, 2, SpvLimUniform),
    ).Items())))
    Assert(SpvLimCheck(SpvLimBuild(a, SpvLimShapeOf(0, 4, 2, SpvLimUniform)).Items()).IsNone())
    // A member offset that ends exactly at 2^32 - 1 is accepted, one byte more is not.
    var at_cap := SpvLimShapeOf(4, 1, 1, SpvLimStorage)
    at_cap.off = 0xFFFFFFFB
    Assert(SpvLimCheck(SpvLimBuild(a, at_cap).Items()).IsNone())
    var past_cap := at_cap
    past_cap.off = 0xFFFFFFFC
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimBuild(a, past_cap).Items())))
    // A vector or matrix that crosses the boundary.
    var vec := SpvLimShapeOf(0x40000000, 2, 1, SpvLimUniform)
    vec.wrap = SpvOpTypeVector
    vec.wrap_n = 2
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimBuild(a, vec).Items())))
    var mat := vec
    mat.wrap = SpvOpTypeMatrix
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimBuild(a, mat).Items())))
    // Small vectors and matrices in a push-constant block still pass.
    var pvec := SpvLimShapeOf(0, 1, 0, SpvLimPush)
    pvec.wrap = SpvOpTypeVector
    pvec.wrap_n = 4
    Assert(SpvLimCheck(SpvLimBuild(a, pvec).Items()).IsNone())
}

test "spirv type size: reflected block sizes are exact" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    // f32[4] with stride 16 is 64 bytes.
    b1 := SpvLimBuild(a, SpvLimShapeOf(16, 4, 1, SpvLimStorage))
    r1 := try ReflectSpirv(h, b1.Items(), Stage.Compute, "main")
    Assert(r1.bindings.Len() == 1)
    Assert(r1.bindings[0].block_size == 64)
    r1.Free(h)
    // f32[4][4] with implicit strides is 64 bytes; at offset 8 the block is 72.
    var sh := SpvLimShapeOf(0, 4, 2, SpvLimUniform)
    sh.off = 8
    b2 := SpvLimBuild(a, sh)
    r2 := try ReflectSpirv(h, b2.Items(), Stage.Compute, "main")
    Assert(r2.bindings[0].block_size == 72)
    r2.Free(h)
    // A push-constant vec4 is 16 bytes.
    var pv := SpvLimShapeOf(0, 1, 0, SpvLimPush)
    pv.wrap = SpvOpTypeVector
    pv.wrap_n = 4
    b3 := SpvLimBuild(a, pv)
    r3 := try ReflectSpirv(h, b3.Items(), Stage.Compute, "main")
    Assert(r3.push_size == 16)
    r3.Free(h)
}

// A uniform block over one f32 after `count` filler instructions of kind
// `which`: 0 OpDecorate Location, 1 OpMemberDecorate Offset, 2 OpDecorate
// RelaxedPrecision, 3 OpConstant u32, 4 OpSpecConstant u32, 5 OpConstant f32.
SpvLimFlood(a: &Arena, which: int, count: int): List[u8] {
    var buf := List[u8].New(a)
    bound := if count + 2000 > 8192 { Cast[u32](count + 2000) } else { u32(8192) }
    SpvLimStart(a, mut buf, bound)
    SpvLimBlockDecs(a, mut buf)
    for k in 0..count {
        id := Cast[u32](1000 + k)
        if which == 0 {
            PushOp3(a, mut buf, SpvOpDecorate, id, SpvDecLocation, Cast[u32](k))
        } else if which == 1 {
            PushOp4(a, mut buf, SpvOpMemberDecorate, id, 0, SpvDecOffset, 0)
        } else if which == 2 {
            PushOp2(a, mut buf, SpvOpDecorate, id, 0)
        }
    }
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypeInt, 3, 32, 0)
    for k in 0..count {
        id := Cast[u32](1000 + k)
        if which == 3 {
            PushOp3(a, mut buf, SpvOpConstant, 3, id, Cast[u32](k))
        } else if which == 4 {
            PushOp3(a, mut buf, SpvOpSpecConstant, 3, id, Cast[u32](k))
        } else if which == 5 {
            PushOp3(a, mut buf, SpvOpConstant, 2, id, 0x3F800000)
        }
    }
    SpvLimTail(a, mut buf, 2, SpvLimUniform)
    return buf
}

test "spirv decorations: stack limit and dynamic limit enforce LimitExceeded" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    // The block itself carries three decorations.
    // CheckSpirv (zero-alloc stack fast path): SpvFixedMaxDecorations (2,048).
    Assert(SpvLimCheck(SpvLimFlood(a, 0, SpvFixedMaxDecorations - 3).Items()).IsNone())
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimFlood(a, 0, SpvFixedMaxDecorations - 2).Items())))
    Assert(SpvLimCheck(SpvLimFlood(a, 1, SpvFixedMaxDecorations - 3).Items()).IsNone())
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimFlood(a, 1, SpvFixedMaxDecorations - 2).Items())))
    // ReflectSpirv (dynamic): accepts past stack limit and enforces SpvMaxDecorations (131,072).
    Assert(SpvLimReflect(h, SpvLimFlood(a, 1, SpvFixedMaxDecorations - 2).Items()).IsNone())
    Assert(SpvLimReflect(h, SpvLimFlood(a, 0, SpvMaxDecorations - 3).Items()).IsNone())
    Assert(SpvLimIsLimit(SpvLimReflect(h, SpvLimFlood(a, 1, SpvMaxDecorations - 2).Items())))
}

test "spirv decorations: a binding past the limit is not dropped" (sys: &System) {
    a := sys.arena
    // Two variables share (set 0, binding 0), after fillers past the stack limit.
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 8192)
    PushOp2(a, mut buf, SpvOpDecorate, 90, SpvDecBlock)
    for k in 0..(SpvFixedMaxDecorations - 1) {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](1000 + k), SpvDecLocation, 0)
    }
    PushOp3(a, mut buf, SpvOpDecorate, 99, SpvDecDescriptorSet, 0)
    PushOp3(a, mut buf, SpvOpDecorate, 99, SpvDecBinding, 0)
    PushOp3(a, mut buf, SpvOpDecorate, 97, SpvDecDescriptorSet, 0)
    PushOp3(a, mut buf, SpvOpDecorate, 97, SpvDecBinding, 0)
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp2(a, mut buf, SpvOpTypeStruct, 90, 2)
    PushOp3(a, mut buf, SpvOpTypePointer, 91, SpvScUniform, 90)
    PushOp3(a, mut buf, SpvOpVariable, 91, 99, SpvScUniform)
    PushOp3(a, mut buf, SpvOpVariable, 91, 97, SpvScUniform)
    Assert(SpvLimIsLimit(SpvLimCheck(buf.Items())))
    // Dynamic ReflectSpirv reads all decorations and catches the duplicate binding!
    Assert(SpvLimIs(SpvLimReflect(sys.heap.Alloc(), buf.Items()), Misuse.ShaderMismatch))
}

test "spirv decorations: ones the reader never reads do not count" (sys: &System) {
    Assert(SpvLimCheck(SpvLimFlood(sys.arena, 2, 4000).Items()).IsNone())
}

test "spirv constants: stack limit and dynamic limit enforce LimitExceeded" (sys: &System) {
    a := sys.arena
    h := sys.heap.Alloc()
    // CheckSpirv (zero-alloc stack fast path): SpvFixedMaxIntConsts (512).
    Assert(SpvLimCheck(SpvLimFlood(a, 3, SpvFixedMaxIntConsts).Items()).IsNone())
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimFlood(a, 3, SpvFixedMaxIntConsts + 1).Items())))
    Assert(SpvLimCheck(SpvLimFlood(a, 4, SpvFixedMaxIntConsts).Items()).IsNone())
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLimFlood(a, 4, SpvFixedMaxIntConsts + 1).Items())))
    // ReflectSpirv (dynamic): accepts past stack limit and enforces SpvMaxIntConsts (32,768).
    Assert(SpvLimReflect(h, SpvLimFlood(a, 3, SpvFixedMaxIntConsts + 1).Items()).IsNone())
    Assert(SpvLimReflect(h, SpvLimFlood(a, 3, SpvMaxIntConsts).Items()).IsNone())
    Assert(SpvLimIsLimit(SpvLimReflect(h, SpvLimFlood(a, 3, SpvMaxIntConsts + 1).Items())))
}

test "spirv constants: an array length past the limit is not dropped" (sys: &System) {
    a := sys.arena
    // The length of f32[1000] is the (SpvMaxIntConsts + 1)th integer constant;
    // dropping it would reflect the block as 4 bytes.
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, Cast[u32](SpvMaxIntConsts + 2000))
    SpvLimBlockDecs(a, mut buf)
    PushOp3(a, mut buf, SpvOpDecorate, 10, SpvDecArrayStride, 4)
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypeInt, 3, 32, 0)
    for k in 0..SpvMaxIntConsts {
        PushOp3(a, mut buf, SpvOpConstant, 3, Cast[u32](1000 + k), Cast[u32](k))
    }
    PushOp3(a, mut buf, SpvOpConstant, 3, 4, 1000)
    PushOp3(a, mut buf, SpvOpTypeArray, 10, 2, 4)
    SpvLimTail(a, mut buf, 10, SpvLimStorage)
    Assert(SpvLimIsLimit(SpvLimReflect(sys.heap.Alloc(), buf.Items())))
}

test "spirv constants: non-integer constants do not count" (sys: &System) {
    Assert(SpvLimCheck(SpvLimFlood(sys.arena, 5, 600).Items()).IsNone())
}

test "spirv type size: a doubling struct chain is sized in linear time" (sys: &System) {
    a := sys.arena
    // S0 is empty and S(k) holds two S(k-1): a naive walk visits 2^60 members.
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 400)
    SpvLimBlockDecs(a, mut buf)
    PushOp(a, mut buf, SpvOpTypeStruct, 2)
    PushWord(a, mut buf, 200)
    for k in 1..61 {
        PushOp3(
            a,
            mut buf,
            SpvOpTypeStruct,
            Cast[u32](200 + k),
            Cast[u32](199 + k),
            Cast[u32](199 + k),
        )
    }
    SpvLimTail(a, mut buf, 260, SpvLimStorage)
    Assert(SpvLimCheck(buf.Items()).IsNone())

    // With an f32 at the bottom the chain passes 4 GiB at S30.
    var big := List[u8].New(a)
    SpvLimStart(a, mut big, 400)
    SpvLimBlockDecs(a, mut big)
    PushOp2(a, mut big, SpvOpTypeFloat, 2, 32)
    PushOp2(a, mut big, SpvOpTypeStruct, 200, 2)
    for k in 1..61 {
        PushOp3(
            a,
            mut big,
            SpvOpTypeStruct,
            Cast[u32](200 + k),
            Cast[u32](199 + k),
            Cast[u32](199 + k),
        )
    }
    SpvLimTail(a, mut big, 260, SpvLimStorage)
    Assert(SpvLimIsLimit(SpvLimCheck(big.Items())))
}

test "spirv type opcodes without a result word are BadShader" (sys: &System) {
    a := sys.arena
    ops: [8]u16 = [31, 33, 34, 35, 36, 37, 38, 39]
    for i in 0..8 {
        // As the last word of the module.
        var last := List[u8].New(a)
        PushHeader(a, mut last, 0x00010600, 10)
        PushOp(a, mut last, ops[i], 1)
        Assert(SpvLimIs(SpvLimCheck(last.Items()), Misuse.BadShader))
        // In the middle of a module.
        var mid := List[u8].New(a)
        SpvLimStart(a, mut mid, 10)
        PushOp(a, mut mid, ops[i], 1)
        PushOp2(a, mut mid, SpvOpTypeFloat, 2, 32)
        Assert(SpvLimIs(SpvLimCheck(mid.Items()), Misuse.BadShader))
    }
}

// The reflected size of a storage block whose members are the first n of
// mem, over these types: 2 f32, 11 vec4, 12 f32[3] (stride 4), 13 runtime
// f32[], 14 vec3, 15 mat3 of vec3, 16 mat2 of vec4, 17 bool, 18 f64. decs 1
// puts member 0 at offset 16 and member 1 at offset 0; decs 2 gives 13 a
// stride of 8.
SpvLimSized(sys: &System, mem: [4]u32, n: int, decs: int): Error!int {
    a := sys.arena
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 200)
    SpvLimBlockDecs(a, mut buf)
    PushOp3(a, mut buf, SpvOpDecorate, 12, SpvDecArrayStride, 4)
    if decs == 1 {
        PushOp4(a, mut buf, SpvOpMemberDecorate, 90, 0, SpvDecOffset, 16)
        PushOp4(a, mut buf, SpvOpMemberDecorate, 90, 1, SpvDecOffset, 0)
    } else if decs == 2 {
        PushOp3(a, mut buf, SpvOpDecorate, 13, SpvDecArrayStride, 8)
    }
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypeInt, 3, 32, 0)
    PushOp3(a, mut buf, SpvOpConstant, 3, 4, 3)
    PushOp3(a, mut buf, SpvOpTypeVector, 11, 2, 4)
    PushOp3(a, mut buf, SpvOpTypeArray, 12, 2, 4)
    PushOp2(a, mut buf, SpvOpTypeRuntimeArray, 13, 2)
    PushOp3(a, mut buf, SpvOpTypeVector, 14, 2, 3)
    PushOp3(a, mut buf, SpvOpTypeMatrix, 15, 14, 3)
    PushOp3(a, mut buf, SpvOpTypeMatrix, 16, 11, 2)
    PushOp1(a, mut buf, SpvOpTypeBool, 17)
    PushOp2(a, mut buf, SpvOpTypeFloat, 18, 64)
    PushOp(a, mut buf, SpvOpTypeStruct, 2 + n)
    PushWord(a, mut buf, 90)
    for i in 0..n {
        PushWord(a, mut buf, mem[i])
    }
    PushOp3(a, mut buf, SpvOpTypePointer, 91, SpvScStorageBuffer, 90)
    PushOp3(a, mut buf, SpvOpVariable, 91, 99, SpvScStorageBuffer)
    h := sys.heap.Alloc()
    r := try ReflectSpirv(h, buf.Items(), Stage.Compute, "main")
    size := r.bindings[0].block_size
    r.Free(h)
    return size
}

test "spirv type size: struct, runtime array, matrix, bool and f64 sizes are exact" (sys: &System) {
    // f32 at 0, vec4 at 4, f32[3] at 20: 32 bytes.
    Assert(try SpvLimSized(sys, [2, 11, 12, 0], 3, 0) == 32)
    // f32 at 16 and vec4 at 0: the block ends at 20.
    Assert(try SpvLimSized(sys, [2, 11, 0, 0], 2, 1) == 20)
    // f32 then a runtime array: one element, of its stride or its size.
    Assert(try SpvLimSized(sys, [2, 13, 0, 0], 2, 2) == 12)
    Assert(try SpvLimSized(sys, [2, 13, 0, 0], 2, 0) == 8)
    // mat3 of vec3 has 16-byte columns (48), mat2 of vec4 is 32.
    Assert(try SpvLimSized(sys, [15, 0, 0, 0], 1, 0) == 48)
    Assert(try SpvLimSized(sys, [15, 16, 0, 0], 2, 0) == 80)
    // bool is 4 bytes and f64 8.
    Assert(try SpvLimSized(sys, [17, 18, 0, 0], 2, 0) == 12)
    // The same member type twice is sized the same both times.
    Assert(try SpvLimSized(sys, [11, 11, 11, 11], 4, 0) == 64)
}
