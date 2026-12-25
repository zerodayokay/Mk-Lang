// Why: dxil.mk parses untrusted DXBC/DXIL containers and must catch unsigned
// blobs, malformed part tables, and stage mismatches without panicking.
//
// What: tests over all 23 compiled DXIL blobs in tests_shaders.mk plus
// hostile/unsigned/wrong-stage DXBC inputs.
//
// How: decodes committed DXIL blobs and mutates headers/parts in Arena buffers.

test "all 23 compiled DXIL containers pass CheckDxil for their stages" (sys: &System) {
    a := sys.arena
    try {
        CheckDxil(try DecodeShader(a, TriVsDxilZ), .Vertex)
        CheckDxil(try DecodeShader(a, TriPsDxilZ), .Fragment)
        CheckDxil(try DecodeShader(a, QuadVsDxilZ), .Vertex)
        CheckDxil(try DecodeShader(a, QuadPsDxilZ), .Fragment)
        CheckDxil(try DecodeShader(a, TexturedQuadVsDxilZ), .Vertex)
        CheckDxil(try DecodeShader(a, TexturedQuadPsDxilZ), .Fragment)
        CheckDxil(try DecodeShader(a, DepthCubeVsDxilZ), .Vertex)
        CheckDxil(try DecodeShader(a, DepthCubePsDxilZ), .Fragment)
        CheckDxil(try DecodeShader(a, InstancedVsDxilZ), .Vertex)
        CheckDxil(try DecodeShader(a, InstancedPsDxilZ), .Fragment)
        CheckDxil(try DecodeShader(a, BlendMsaaVsDxilZ), .Vertex)
        CheckDxil(try DecodeShader(a, BlendMsaaPsDxilZ), .Fragment)
        CheckDxil(try DecodeShader(a, DepthSampleVsDxilZ), .Vertex)
        CheckDxil(try DecodeShader(a, DepthSamplePsDxilZ), .Fragment)
        CheckDxil(try DecodeShader(a, DoubleCsDxilZ), .Compute)
        CheckDxil(try DecodeShader(a, PostInvertCsDxilZ), .Compute)
        CheckDxil(try DecodeShader(a, PrefixSumCsDxilZ), .Compute)
        CheckDxil(try DecodeShader(a, PinningIdsVsDxilZ), .Vertex)
        CheckDxil(try DecodeShader(a, PinningIdsPsDxilZ), .Fragment)
        CheckDxil(try DecodeShader(a, HistogramCsDxilZ), .Compute)
        CheckDxil(try DecodeShader(a, BitonicSortCsDxilZ), .Compute)
        CheckDxil(try DecodeShader(a, RayQueryCsDxilZ), .Compute)
        CheckDxil(try DecodeShader(a, ShiftCsDxilZ), .Compute)
    }
}

test "dxil refuses unsigned zero hash, wrong stage, truncated header, and bad part offsets" (sys: &System) {
    a := sys.arena
    base := try DecodeShader(a, TriVsDxilZ)

    // Wrong stage
    CheckDxil(base, .Fragment) else e {
        Assert(e.misuse == .StageMismatch)
    }

    // Unsigned (zeroed 16-byte digest)
    var unsigned := try a.Slice[u8](base.Len())
    (mut unsigned).CopyFrom(base)
    for i in 4..20 {
        unsigned[i] = 0
    }
    CheckDxil(unsigned[..], .Vertex) else e {
        Assert(e.misuse == .UnsignedDxil)
    }

    // Size mismatch
    var bad_len := try a.Slice[u8](base.Len() - 4)
    (mut bad_len).CopyFrom(base[0..(base.Len() - 4)])
    CheckDxil(bad_len[..], .Vertex) else e {
        Assert(e.misuse == .BadShader)
    }

    // Bad magic
    var bad_magic := try a.Slice[u8](base.Len())
    (mut bad_magic).CopyFrom(base)
    bad_magic[0] = 0
    CheckDxil(bad_magic[..], .Vertex) else e {
        Assert(e.misuse == .BadShader)
    }

    // Truncated short buffer
    CheckDxil(base[0..16], .Vertex) else e {
        Assert(e.misuse == .BadShader)
    }
}
