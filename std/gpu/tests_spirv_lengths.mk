// Why: the pipeline trusts a reflected block size to refuse a buffer smaller
// than the block, so an array length the reader misreads must fail, never
// shrink the size; and a type shared by many uses must not be re-walked per
// use, or a small module hangs the reader.
//
// What: array lengths from 8/16/32/64-bit, wider, signed and unsigned, zero,
// negative, undeclared-type and non-constant ids; a push-constant block and
// 64 bindings that share one wide type; decoration lookups in any order, the
// first of equal decorations winning, and member indices past 2^31.
//
// How: builds modules with the Push* helpers of tests_spirv.mk and the
// SpvLim* helpers of tests_spirv_limits.mk, and asserts the exact Misuse or
// reflected size from CheckSpirv and ReflectSpirv. A hang fails the run's
// timeout, so the wide-type tests each have their own block.

// A storage block over f32[%4] with ArrayStride 4, where %4 is an `op`
// instruction of integer type %3 (width, signed) holding the first n words of
// val. With late_type, %3 is declared after %4.
SpvLenBuild(
    a: &Arena,
    op: u16,
    width: u32,
    signed: u32,
    val: [2]u32,
    n: int,
    late_type: bool,
): List[u8] {
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 200)
    SpvLimBlockDecs(a, mut buf)
    PushOp3(a, mut buf, SpvOpDecorate, 10, SpvDecArrayStride, 4)
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    if !late_type {
        PushOp3(a, mut buf, SpvOpTypeInt, 3, width, signed)
    }
    PushOp(a, mut buf, op, 3 + n)
    PushWord(a, mut buf, 3)
    PushWord(a, mut buf, 4)
    for i in 0..n {
        PushWord(a, mut buf, val[i])
    }
    if late_type {
        PushOp3(a, mut buf, SpvOpTypeInt, 3, width, signed)
    }
    PushOp3(a, mut buf, SpvOpTypeArray, 10, 2, 4)
    SpvLimTail(a, mut buf, 10, SpvLimStorage)
    return buf
}

// An OpConstant array length of the given integer type, declared in order.
SpvLenConst(a: &Arena, width: u32, signed: u32, lo: u32, hi: u32): List[u8] {
    n := if width > 32 { 2 } else { 1 }
    return SpvLenBuild(a, SpvOpConstant, width, signed, [lo, hi], n, false)
}

// The reflected block size of b's single binding.
SpvLenSize(sys: &System, b: []u8): Error!int {
    h := sys.heap.Alloc()
    r := try ReflectSpirv(h, b, Stage.Compute, "main")
    Assert(r.bindings.Len() == 1)
    size := r.bindings[0].block_size
    r.Free(h)
    return size
}

test "spirv array length: a constant whose type is not declared yet is BadShader" (sys: &System) {
    a := sys.arena
    late := SpvLenBuild(a, SpvOpConstant, 32, 0, [1000, 0], 1, true)
    Assert(SpvLimIs(SpvLimCheck(late.Items()), Misuse.BadShader))
    Assert(SpvLimIs(SpvLimReflect(sys.heap.Alloc(), late.Items()), Misuse.BadShader))
    spec := SpvLenBuild(a, SpvOpSpecConstant, 32, 0, [1000, 0], 1, true)
    Assert(SpvLimIs(SpvLimCheck(spec.Items()), Misuse.BadShader))
    // A type id that is never declared.
    var none_ty := List[u8].New(a)
    SpvLimStart(a, mut none_ty, 200)
    SpvLimBlockDecs(a, mut none_ty)
    PushOp3(a, mut none_ty, SpvOpDecorate, 10, SpvDecArrayStride, 4)
    PushOp2(a, mut none_ty, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut none_ty, SpvOpConstant, 77, 4, 1000)
    PushOp3(a, mut none_ty, SpvOpTypeArray, 10, 2, 4)
    SpvLimTail(a, mut none_ty, 10, SpvLimStorage)
    Assert(SpvLimIs(SpvLimCheck(none_ty.Items()), Misuse.BadShader))
    // Declared in order, the same length reflects as 4,000 bytes.
    Assert(try SpvLenSize(
        sys,
        SpvLenBuild(a, SpvOpConstant, 32, 0, [1000, 0], 1, false).Items(),
    ) == 4000)
    Assert(try SpvLenSize(
        sys,
        SpvLenBuild(a, SpvOpSpecConstant, 32, 0, [1000, 0], 1, false).Items(),
    ) == 4000)
}

test "spirv array length: a 64-bit length is read in full" (sys: &System) {
    a := sys.arena
    // 2^32 + 1 elements: the high word must not be dropped.
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLenConst(a, 64, 0, 1, 1).Items())))
    Assert(SpvLimIsLimit(SpvLimReflect(sys.heap.Alloc(), SpvLenConst(a, 64, 0, 1, 1).Items())))
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLenConst(a, 64, 1, 1, 1).Items())))
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLenConst(a, 64, 0, 0, 0x7FFFFFFF).Items())))
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLenConst(a, 64, 0, 0xFFFFFFFF, 0xFFFFFFFF).Items())))
    spec := SpvLenBuild(a, SpvOpSpecConstant, 64, 0, [1, 1], 2, false)
    Assert(SpvLimIsLimit(SpvLimCheck(spec.Items())))
    // A 64-bit length below 2^32 is exact.
    Assert(try SpvLenSize(sys, SpvLenConst(a, 64, 0, 1000, 0).Items()) == 4000)
    Assert(try SpvLenSize(sys, SpvLenConst(a, 64, 1, 1000, 0).Items()) == 4000)
    // 2^32 - 1 elements of 4 bytes is past the 4 GiB type size.
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLenConst(a, 64, 0, 0xFFFFFFFF, 0).Items())))
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLenConst(a, 32, 0, 0xFFFFFFFF, 0).Items())))
}

test "spirv array length: a 64-bit constant needs two value words" (sys: &System) {
    a := sys.arena
    one := SpvLenBuild(a, SpvOpConstant, 64, 0, [1000, 0], 1, false)
    Assert(SpvLimIs(SpvLimCheck(one.Items()), Misuse.BadShader))
    spec := SpvLenBuild(a, SpvOpSpecConstant, 64, 0, [1000, 0], 1, false)
    Assert(SpvLimIs(SpvLimCheck(spec.Items()), Misuse.BadShader))
}

test "spirv array length: narrow lengths are exact" (sys: &System) {
    a := sys.arena
    Assert(try SpvLenSize(sys, SpvLenConst(a, 32, 1, 1000, 0).Items()) == 4000)
    Assert(try SpvLenSize(sys, SpvLenConst(a, 16, 0, 1000, 0).Items()) == 4000)
    Assert(try SpvLenSize(sys, SpvLenConst(a, 8, 0, 200, 0).Items()) == 800)
    Assert(try SpvLenSize(sys, SpvLenConst(a, 32, 0, 1, 0).Items()) == 4)
}

test "spirv array length: zero and negative lengths are BadShader" (sys: &System) {
    a := sys.arena
    Assert(SpvLimIs(SpvLimCheck(SpvLenConst(a, 32, 0, 0, 0).Items()), Misuse.BadShader))
    Assert(SpvLimIs(SpvLimCheck(SpvLenConst(a, 64, 0, 0, 0).Items()), Misuse.BadShader))
    Assert(SpvLimIs(SpvLimCheck(SpvLenConst(a, 32, 1, 0xFFFFFFFF, 0).Items()), Misuse.BadShader))
    Assert(SpvLimIs(SpvLimCheck(SpvLenConst(a, 32, 1, 0x80000000, 0).Items()), Misuse.BadShader))
    // A narrow signed value is sign-extended into its word.
    Assert(SpvLimIs(SpvLimCheck(SpvLenConst(a, 16, 1, 0xFFFFFFFF, 0).Items()), Misuse.BadShader))
    Assert(SpvLimIs(
        SpvLimCheck(SpvLenConst(a, 64, 1, 0xFFFFFFFF, 0xFFFFFFFF).Items()),
        Misuse.BadShader,
    ))
    Assert(SpvLimIs(SpvLimCheck(SpvLenConst(a, 64, 1, 0, 0x80000000).Items()), Misuse.BadShader))
    Assert(SpvLimIs(
        SpvLimReflect(sys.heap.Alloc(), SpvLenConst(a, 32, 1, 0xFFFFFFFF, 0).Items()),
        Misuse.BadShader,
    ))
    // The same words read unsigned are a large, valid length.
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLenConst(a, 32, 0, 0x80000000, 0).Items())))
}

test "spirv array length: a length that is no integer constant is ShaderMismatch" (sys: &System) {
    a := sys.arena
    // %4 is a float constant.
    var flt := List[u8].New(a)
    SpvLimStart(a, mut flt, 200)
    SpvLimBlockDecs(a, mut flt)
    PushOp3(a, mut flt, SpvOpDecorate, 10, SpvDecArrayStride, 4)
    PushOp2(a, mut flt, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut flt, SpvOpConstant, 2, 4, 0x447A0000)
    PushOp3(a, mut flt, SpvOpTypeArray, 10, 2, 4)
    SpvLimTail(a, mut flt, 10, SpvLimStorage)
    Assert(SpvLimIs(SpvLimCheck(flt.Items()), Misuse.ShaderMismatch))
    Assert(SpvLimIs(SpvLimReflect(sys.heap.Alloc(), flt.Items()), Misuse.ShaderMismatch))
    // %4 is an OpSpecConstantOp, whose value the reader does not evaluate.
    op := SpvLenBuild(a, SpvOpSpecConstantOp, 32, 0, [128, 0], 1, false)
    Assert(SpvLimIs(SpvLimCheck(op.Items()), Misuse.ShaderMismatch))
    // %4 is never defined.
    var undef := List[u8].New(a)
    SpvLimStart(a, mut undef, 200)
    SpvLimBlockDecs(a, mut undef)
    PushOp3(a, mut undef, SpvOpDecorate, 10, SpvDecArrayStride, 4)
    PushOp2(a, mut undef, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut undef, SpvOpTypeInt, 3, 32, 0)
    PushOp3(a, mut undef, SpvOpTypeArray, 10, 2, 4)
    SpvLimTail(a, mut undef, 10, SpvLimStorage)
    Assert(SpvLimIs(SpvLimCheck(undef.Items()), Misuse.ShaderMismatch))
}

// The largest member count an OpTypeStruct can encode.
const SpvLenWide: int = 65533

SpvLenWideStruct(a: &Arena, buf: mut List[u8], id: u32, member: u32) {
    PushOp(a, buf, SpvOpTypeStruct, 2 + SpvLenWide)
    PushWord(a, buf, id)
    for _ in 0..SpvLenWide {
        PushWord(a, buf, member)
    }
}

test "spirv push constants: a wide block over a wide shared type is checked once" (sys: &System) {
    a := sys.arena
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 8192)
    for k in 0..1000 {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](1000 + k), SpvDecLocation, 0)
    }
    // E is empty, S holds 65,533 E, V is a two-vector of S, and the
    // push-constant block holds 65,533 V.
    PushOp1(a, mut buf, SpvOpTypeStruct, 50)
    SpvLenWideStruct(a, mut buf, 51, 50)
    PushOp3(a, mut buf, SpvOpTypeVector, 52, 51, 2)
    SpvLenWideStruct(a, mut buf, 92, 52)
    PushOp3(a, mut buf, SpvOpTypePointer, 93, SpvScPushConstant, 92)
    PushOp3(a, mut buf, SpvOpVariable, 93, 98, SpvScPushConstant)
    Assert(SpvLimCheck(buf.Items()).IsNone())
    h := sys.heap.Alloc()
    r := try ReflectSpirv(h, buf.Items(), Stage.Compute, "main")
    Assert(r.push_size == 0)
    r.Free(h)
}

test "spirv push constants: a wide block of scalars with offsets is checked once" (sys: &System) {
    a := sys.arena
    // 65,533 f32 members at offsets 4 * i, after 1,000 unrelated decorations.
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 8192)
    for k in 0..1000 {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](1000 + k), SpvDecLocation, 0)
    }
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    SpvLenWideStruct(a, mut buf, 92, 2)
    PushOp3(a, mut buf, SpvOpTypePointer, 93, SpvScPushConstant, 92)
    PushOp3(a, mut buf, SpvOpVariable, 93, 98, SpvScPushConstant)
    h := sys.heap.Alloc()
    r := try ReflectSpirv(h, buf.Items(), Stage.Compute, "main")
    Assert(r.push_size == 4 * SpvLenWide)
    r.Free(h)
}

test "spirv bindings: 64 bindings over shared wide structs size them once" (sys: &System) {
    a := sys.arena
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 8192)
    PushOp2(a, mut buf, SpvOpDecorate, 90, SpvDecBlock)
    for k in 0..64 {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](300 + k), SpvDecDescriptorSet, 0)
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](300 + k), SpvDecBinding, Cast[u32](k))
    }
    for k in 0..800 {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](1000 + k), SpvDecLocation, 0)
    }
    // S1..S4 each hold 65,533 f32; every binding's block holds S1..S4.
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    for k in 0..4 {
        SpvLenWideStruct(a, mut buf, Cast[u32](50 + k), 2)
    }
    PushOp(a, mut buf, SpvOpTypeStruct, 6)
    PushWord(a, mut buf, 90)
    for k in 0..4 {
        PushWord(a, mut buf, Cast[u32](50 + k))
    }
    PushOp3(a, mut buf, SpvOpTypePointer, 91, SpvScStorageBuffer, 90)
    for k in 0..64 {
        PushOp3(a, mut buf, SpvOpVariable, 91, Cast[u32](300 + k), SpvScStorageBuffer)
    }
    Assert(SpvLimCheck(buf.Items()).IsNone())
    h := sys.heap.Alloc()
    r := try ReflectSpirv(h, buf.Items(), Stage.Compute, "main")
    Assert(r.bindings.Len() == 64)
    for i in 0..64 {
        Assert(r.bindings[i].block_size == 16 * SpvLenWide)
    }
    r.Free(h)
}

test "spirv decorations: the first of two equal decorations wins, in any order" (sys: &System) {
    a := sys.arena
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 200)
    // Decorations out of target order, with Binding given twice.
    PushOp3(a, mut buf, SpvOpDecorate, 99, SpvDecBinding, 5)
    PushOp4(a, mut buf, SpvOpMemberDecorate, 90, 1, SpvDecOffset, 0)
    PushOp2(a, mut buf, SpvOpDecorate, 90, SpvDecBlock)
    PushOp3(a, mut buf, SpvOpDecorate, 99, SpvDecDescriptorSet, 2)
    PushOp4(a, mut buf, SpvOpMemberDecorate, 90, 0, SpvDecOffset, 16)
    PushOp3(a, mut buf, SpvOpDecorate, 99, SpvDecBinding, 7)
    PushOp4(a, mut buf, SpvOpMemberDecorate, 90, 0, SpvDecOffset, 32)
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypeVector, 11, 2, 4)
    PushOp3(a, mut buf, SpvOpTypeStruct, 90, 2, 11)
    PushOp3(a, mut buf, SpvOpTypePointer, 91, SpvScUniform, 90)
    PushOp3(a, mut buf, SpvOpVariable, 91, 99, SpvScUniform)
    h := sys.heap.Alloc()
    r := try ReflectSpirv(h, buf.Items(), Stage.Compute, "main")
    Assert(r.bindings.Len() == 1)
    Assert(r.bindings[0].set == 2)
    Assert(r.bindings[0].binding == 5)
    Assert(r.bindings[0].kind == SpvBindUniform)
    // f32 at 16, vec4 at 0: the block ends at 20.
    Assert(r.bindings[0].block_size == 20)
    r.Free(h)
}

test "spirv decorations: a member index past 2^31 is BadShader" (sys: &System) {
    a := sys.arena
    for m in [u32(0x80000000), u32(0xFFFFFFFF)] {
        var buf := List[u8].New(a)
        SpvLimStart(a, mut buf, 200)
        PushOp3(a, mut buf, SpvOpMemberDecorate, 90, m, SpvDecBlock)
        PushOp3(a, mut buf, SpvOpDecorate, 99, SpvDecDescriptorSet, 0)
        PushOp3(a, mut buf, SpvOpDecorate, 99, SpvDecBinding, 0)
        PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
        SpvLimTail(a, mut buf, 2, SpvLimUniform)
        Assert(SpvLimIs(SpvLimCheck(buf.Items()), Misuse.BadShader))
    }
}

// A storage block over f32[%4] with ArrayStride stride, where %4 is an
// OpConstant of integer type %3 (width) holding words.
SpvLenWords(a: &Arena, stride: u32, width: u32, words: []u32): List[u8] {
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 200)
    SpvLimBlockDecs(a, mut buf)
    PushOp3(a, mut buf, SpvOpDecorate, 10, SpvDecArrayStride, stride)
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypeInt, 3, width, 0)
    PushOp(a, mut buf, SpvOpConstant, 3 + words.Len())
    PushWord(a, mut buf, 3)
    PushWord(a, mut buf, 4)
    for w in words {
        PushWord(a, mut buf, w)
    }
    PushOp3(a, mut buf, SpvOpTypeArray, 10, 2, 4)
    SpvLimTail(a, mut buf, 10, SpvLimStorage)
    return buf
}

test "spirv array length: an integer type wider than 64 bits is BadShader" (sys: &System) {
    a := sys.arena
    w128: [4]u32 = [1, 0, 1, 0]
    Assert(SpvLimIs(SpvLimCheck(SpvLenWords(a, 4, 128, &w128).Items()), Misuse.BadShader))
    w96: [3]u32 = [1, 0, 1]
    Assert(SpvLimIs(SpvLimCheck(SpvLenWords(a, 4, 96, &w96).Items()), Misuse.BadShader))
    w1: [1]u32 = [1000]
    Assert(SpvLimIs(SpvLimCheck(SpvLenWords(a, 4, 0, &w1).Items()), Misuse.BadShader))
    Assert(SpvLimIs(SpvLimCheck(SpvLenWords(a, 4, 12, &w1).Items()), Misuse.BadShader))
    Assert(try SpvLenSize(sys, SpvLenWords(a, 4, 32, &w1).Items()) == 4000)
}

test "spirv array length: past 2^32 - 1 elements is LimitExceeded even with stride 0" (sys: &System) {
    a := sys.arena
    w64: [2]u32 = [1, 1]
    Assert(SpvLimIsLimit(SpvLimCheck(SpvLenWords(a, 0, 64, &w64).Items())))
    Assert(SpvLimIsLimit(SpvLimReflect(sys.heap.Alloc(), SpvLenWords(a, 0, 64, &w64).Items())))
    // 2^32 - 1 elements of stride 0 is a zero-size, valid array.
    max: [2]u32 = [0xFFFFFFFF, 0]
    Assert(try SpvLenSize(sys, SpvLenWords(a, 0, 64, &max).Items()) == 0)
}
