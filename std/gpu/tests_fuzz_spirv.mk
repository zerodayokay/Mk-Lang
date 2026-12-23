// Why: SPIR-V comes from files and callers the device does not trust, so
// reading a module must end in one of the reader's documented errors
// whatever its bytes, allocate a bounded amount, and turn each refused
// allocation into OutOfMemory with nothing left allocated.
//
// What: the fuzz target FuzzSpirvMem and the test that runs it over seeds
// built here: compiled shaders of each stage, blocks of each kind, 64
// bindings and 64 vertex inputs, and modules past the decoration, constant
// and variable limits.
//
// How: the first input byte picks the stage and the entry point, the rest
// is the module. CheckSpirv and ReflectSpirv under a mem.Limit must agree;
// ReflectSpirv then runs over a mem.Failing for each request number until
// a run makes no request with that number.

import std.mem
import std.testing

// SpvFzBudget is the mem.Limit ReflectSpirv runs under: bounded well above the
// worst-case peak of its dynamic scratch tables and output lists up to the DoS
// caps (32,768 types / 32,768 int consts / 131,072 decorations / 4,096 globals).
const SpvFzBudget = 8388608

// SpvFzRes is one read's outcome: ok, OutOfMemory, or Invalid with misuse
// and at; nbind, ninput and push describe a reflection.
struct SpvFzRes {
    ok: bool
    oom: bool
    misuse: Misuse
    at: int
    nbind: int
    ninput: int
    push: int
}

const SpvFzOk = SpvFzRes(
    ok: true,
    misuse: Misuse.BadShader,
    ..zero
)

SpvFzSame(x: SpvFzRes, y: SpvFzRes): bool {
    return x.ok == y.ok && x.oom == y.oom && x.misuse == y.misuse && x.at == y.at && x.nbind == y.nbind && x.ninput == y.ninput && x.push == y.push
}

// SpvFzStage and SpvFzEntry are the stage and entry point input byte b
// picks: b % 3 the stage, b / 3 % 4 the name.
SpvFzStage(b: u8): Stage {
    k := int(b) % 3
    return if k == 0 { Stage.Vertex } else if k == 1 { Stage.Fragment } else { Stage.Compute }
}

SpvFzEntry(b: u8): str {
    k := (int(b) / 3) % 4
    return if k == 0 { "main" } else if k == 1 { "VsMain" } else if k == 2 { "PsMain" } else { "CsMain" }
}

// SpvFzOf is the outcome of error e, which must be OutOfMemory or Invalid
// with a misuse the reader reports.
SpvFzOf(e: Error): SpvFzRes {
    match e {
        Invalid(misuse, at) {
            Assert(misuse == Misuse.BadShader || misuse == Misuse.LimitExceeded || misuse == Misuse.ShaderMismatch || misuse == Misuse.StageMismatch)
            return SpvFzRes(misuse, at, ..zero)
        }
        OutOfMemory { return SpvFzRes(
            oom: true,
            misuse: Misuse.BadShader,
            ..zero
        ) }
        _ { Panic("the SPIR-V reader failed with an error it does not document") }
    }
}

// SpvFzReflect reads b with ReflectSpirv from al and frees the reflection.
SpvFzReflect(al: &Alloc, b: []u8, st: Stage, en: str): SpvFzRes {
    r := ReflectSpirv(al, b, st, en) else e return SpvFzOf(e)
    Assert(r.bindings.Len() <= SpvMaxGlobals && r.inputs.Len() <= SpvMaxGlobals)
    res := SpvFzRes(
        ok: true,
        oom: false,
        misuse: Misuse.BadShader,
        at: 0,
        nbind: r.bindings.Len(),
        ninput: r.inputs.Len(),
        push: r.push_size,
    )
    r.Free(al)
    return res
}

// FuzzSpirvMem checks module data[1..] for the stage and entry point
// data[0] picks, with CheckSpirv, CheckSpirvWith, and ReflectSpirv under a
// mem.Limit, then with ReflectSpirv failing each allocation in turn. Every
// error is a documented one; CheckSpirvWith and ReflectSpirv always agree;
// CheckSpirv either agrees or reports LimitExceeded when the module exceeds
// its stack-backed bounds; with a failure a result is OutOfMemory or the one
// without; OutOfMemory needs a failure; and every byte comes back.
FuzzSpirvMem(sys: &System, data: []u8) {
    if data.Len() == 0 {
        return
    }
    st := SpvFzStage(data[0])
    en := SpvFzEntry(data[0])
    b := data[1..]
    var chk := SpvFzOk
    CheckSpirv(b, st, en) else e {
        chk = SpvFzOf(e)
    }
    Assert(!chk.oom)
    var chk_dyn := SpvFzOk
    CheckSpirvWith(sys.arena, b, st, en) else e {
        chk_dyn = SpvFzOf(e)
    }
    Assert(!chk_dyn.oom)
    lim := mem.Limit.New(sys.heap.Alloc(), SpvFzBudget)
    base := SpvFzReflect(lim.Alloc(), b, st, en)
    Assert(!base.oom)
    Assert(base.ok == chk_dyn.ok && base.misuse == chk_dyn.misuse && base.at == chk_dyn.at)
    Assert((base.ok == chk.ok && base.misuse == chk.misuse && base.at == chk.at) || (!chk.ok && chk.misuse == Misuse.LimitExceeded))
    Assert(lim.Bytes() == 0)
    var at := 0
    for {
        f := mem.Failing.New(lim.Alloc(), at)
        r := SpvFzReflect(f.Alloc(), b, st, en)
        Assert(SpvFzSame(r, base) || (r.oom && f.Failed() > 0))
        Assert(lim.Bytes() == 0)
        if f.Failed() == 0 {
            break
        }
        at += 1
    }
}

test "FuzzSpirvMem" (sys: &System) {
    testing.FuzzSys(sys, FuzzSpirvMem)
}

// SpvFzSeed is the fuzz input of module b read with the stage and entry
// point sel picks.
SpvFzSeed(a: &Arena, sel: u8, b: []u8): OutOfMemory![]u8 from a {
    out := try a.Slice[u8](b.Len() + 1)
    out[0] = sel
    (mut out[1..]).CopyFrom(b)
    return out[..]
}

// The selector bytes of SpvFzStage and SpvFzEntry for the seeds.
const SpvFzComputeMain: u8 = 2
const SpvFzVertexMain: u8 = 0
const SpvFzVertexVs: u8 = 3
const SpvFzFragmentPs: u8 = 7
const SpvFzComputeCs: u8 = 11

// SpvFzBindings is a compute module with n storage blocks of one f32, each
// at (set 0, binding k).
SpvFzBindings(a: &Arena, n: int): List[u8] {
    var buf := List[u8].New(a)
    SpvLimStart(a, mut buf, 8192)
    PushOp2(a, mut buf, SpvOpDecorate, 90, SpvDecBlock)
    for k in 0..n {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](300 + k), SpvDecDescriptorSet, 0)
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](300 + k), SpvDecBinding, Cast[u32](k))
    }
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp2(a, mut buf, SpvOpTypeStruct, 90, 2)
    PushOp3(a, mut buf, SpvOpTypePointer, 91, SpvScStorageBuffer, 90)
    for k in 0..n {
        PushOp3(a, mut buf, SpvOpVariable, 91, Cast[u32](300 + k), SpvScStorageBuffer)
    }
    return buf
}

// SpvFzInputs is a vertex module "main" with n f32 inputs at locations
// 0..n-1.
SpvFzInputs(a: &Arena, n: int): List[u8] {
    var buf := List[u8].New(a)
    PushHeader(a, mut buf, 0x00010600, 8192)
    PushOp(a, mut buf, SpvOpEntryPoint, 5)
    PushWord(a, mut buf, SpvExecVertex)
    PushWord(a, mut buf, 1)
    PushStrWords(a, mut buf, "main")
    for k in 0..n {
        PushOp3(a, mut buf, SpvOpDecorate, Cast[u32](300 + k), SpvDecLocation, Cast[u32](k))
    }
    PushOp2(a, mut buf, SpvOpTypeFloat, 2, 32)
    PushOp3(a, mut buf, SpvOpTypePointer, 91, SpvScInput, 2)
    for k in 0..n {
        PushOp3(a, mut buf, SpvOpVariable, 91, Cast[u32](300 + k), SpvScInput)
    }
    return buf
}

test "FuzzSpirvMem passes on its seeds" (sys: &System) {
    a := sys.arena
    for z in [TriVsSpirvZ, InstancedVsSpirvZ, PinningIdsVsSpirvZ] {
        FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzVertexVs, try DecodeShader(a, z)))
    }
    for z in [TriPsSpirvZ, TexturedQuadPsSpirvZ, DepthSamplePsSpirvZ, BlendMsaaPsSpirvZ] {
        FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzFragmentPs, try DecodeShader(a, z)))
    }
    for z in [DoubleCsSpirvZ, HistogramCsSpirvZ, BitonicSortCsSpirvZ, PrefixSumCsSpirvZ] {
        FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzComputeCs, try DecodeShader(a, z)))
    }
    // A compiled vertex shader read for the wrong stage and the wrong name.
    FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzComputeCs, try DecodeShader(a, TriVsSpirvZ)))
    FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzVertexMain, try DecodeShader(a, TriVsSpirvZ)))
    var push := SpvLimShapeOf(0, 1, 0, SpvLimPush)
    push.wrap = SpvOpTypeVector
    push.wrap_n = 4
    var big := SpvLimShapeOf(0, 1, 0, SpvLimStorage)
    big.wrap = SpvOpTypeVector
    big.wrap_n = 2
    big.len = 0x80000000
    big.levels = 2
    for sh in [
        SpvLimShapeOf(16, 4, 1, SpvLimStorage),
        SpvLimShapeOf(0, 4, 2, SpvLimUniform),
        push,
        big,
    ] {
        FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzComputeMain, SpvLimBuild(a, sh).Items()))
    }
    for n in [1, 64, 65] {
        FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzComputeMain, SpvFzBindings(a, n).Items()))
        FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzVertexMain, SpvFzInputs(a, n).Items()))
    }
    FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzComputeMain, SpvLimFlood(a, 0, 1022).Items()))
    FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzComputeMain, SpvLimFlood(a, 3, 257).Items()))
    FuzzSpirvMem(sys, try SpvFzSeed(a, SpvFzComputeMain, SpvLenConst(a, 64, 0, 5, 1).Items()))
    FuzzSpirvMem(sys, b"")
    FuzzSpirvMem(sys, b"\x02")
    FuzzSpirvMem(sys, b"\x02\x03\x02\x23\x07")
}

test "ReflectSpirv: 64 bindings and 64 vertex inputs fit the fuzz budget, and a failed allocation ends in OutOfMemory or the same reflection, with nothing kept" (sys: &System) {
    a := sys.arena
    lim := mem.Limit.New(sys.heap.Alloc(), SpvFzBudget)
    b := SpvFzReflect(lim.Alloc(), SpvFzBindings(a, 64).Items(), Stage.Compute, "main")
    Assert(b.ok && b.nbind == 64)
    i := SpvFzReflect(lim.Alloc(), SpvFzInputs(a, 64).Items(), Stage.Vertex, "main")
    Assert(i.ok && i.ninput == 64)
    var fails := 0
    for at in 0..64 {
        f := mem.Failing.New(lim.Alloc(), at)
        r := SpvFzReflect(f.Alloc(), SpvFzBindings(a, 64).Items(), Stage.Compute, "main")
        Assert(lim.Bytes() == 0)
        if f.Failed() == 0 {
            Assert(SpvFzSame(r, b))
            break
        }
        // A refused resize is not fatal: the list moves to a new block.
        Assert(r.oom || SpvFzSame(r, b))
        if r.oom {
            fails += 1
        }
    }
    Assert(fails > 0)
}
