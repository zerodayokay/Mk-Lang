// Why: shaders arrive as precompiled bytecode; SPIR-V describes the
// interface for both backends, so both get the same checks.
//
// What: ShaderCode, Stage, Shader, Device.NewShader, Shader.Close,
// CheckShader.
//
// How: CheckShader calls CheckSpirv with zero allocation; NewShader checks
// SPIR-V (and DXIL on D3D12), builds reflection metadata in the device's
// heap, creates the backend shader handle, and returns a generation-checked
// Shader handle.

/// One logical shader. spirv is always required: it is the interface the
/// library checks for both backends. dxil is required on D3D12 and must
/// come from the same source and compiler run.
export struct ShaderCode {
    export spirv: []u8
    export dxil: []u8
}

/// A shader stage.
export open enum Stage {
    Vertex
    Fragment
    Compute
}

/// A checked shader module.
export linear struct Shader {
    slot: u32
    generation: u32
    device: u32
}

struct ShaderEntry {
    stage: Stage
    refl: SpirvReflection
    entry_buf: [128]u8
    entry_len: int
    native_handle: u64
}

ShaderEntry.Free(self, a: &Alloc) {
    ShaderEntry(refl, ..) := self
    refl.Free(a)
}

/// Checks code (the SPIR-V reader walks the whole module, bounded) and keeps
/// the blob of this device's backend. Errors: Invalid(MissingSpirv),
/// Unsupported (no DXIL on D3D12), Missing(RayQuery) for a ray query shader
/// and Missing(Float32InfNan) for one that declares SignedZeroInfNanPreserve
/// on a device opened without the feature, Invalid(BadShader), also for
/// SPIR-V that reaches memory or acceleration structures other than through
/// its bindings, Invalid(UnsignedDxil), Invalid(StageMismatch). O(blob
/// words); Vulkan makes a VkShaderModule, D3D12 copies the DXIL into the
/// device's heap.
export Device.NewShader(
    mut self,
    code: ShaderCode,
    stage: Stage,
    entry: str,
    label: str,
): Error!Shader {
    try self.CheckAlive()
    if code.spirv.Len() == 0 {
        fail Invalid(misuse: Misuse.MissingSpirv, at: -1)
    }
    a := self.heap.Alloc()
    refl := try ReflectSpirv(a, code.spirv, stage, entry)
    if refl.uses_draw_parameters && !self.state.Ref().draw_params_ok {
        refl.Free(a)
        fail Unsupported
    }
    if refl.uses_ray_query && !self.state.Ref().features.ray_query {
        refl.Free(a)
        fail Missing(feature: Feature.RayQuery)
    }
    if refl.uses_inf_nan && !self.state.Ref().features.float32_inf_nan {
        refl.Free(a)
        fail Missing(feature: Feature.Float32InfNan)
    }
    feats := self.state.Ref().features
    if refl.uses_f16_arith && !feats.shader_f16 {
        refl.Free(a)
        fail Missing(feature: Feature.ShaderF16)
    }
    if (refl.uses_f16_storage || refl.uses_f16_uniform) && !feats.storage_16bit {
        refl.Free(a)
        fail Missing(feature: Feature.Storage16Bit)
    }
    if (refl.subgroup_ops & SubgroupOpBasic) != 0 && !feats.subgroup_basic {
        refl.Free(a)
        fail Missing(feature: Feature.SubgroupBasic)
    }
    if (refl.subgroup_ops & SubgroupOpVote) != 0 && !feats.subgroup_vote {
        refl.Free(a)
        fail Missing(feature: Feature.SubgroupVote)
    }
    if (refl.subgroup_ops & SubgroupOpArithmetic) != 0 && !feats.subgroup_arithmetic {
        refl.Free(a)
        fail Missing(feature: Feature.SubgroupArithmetic)
    }
    if (refl.subgroup_ops & SubgroupOpBallot) != 0 && !feats.subgroup_ballot {
        refl.Free(a)
        fail Missing(feature: Feature.SubgroupBallot)
    }
    if (refl.subgroup_ops & SubgroupOpShuffle) != 0 && !feats.subgroup_shuffle {
        refl.Free(a)
        fail Missing(feature: Feature.SubgroupShuffle)
    }
    if (refl.subgroup_ops & SubgroupOpShuffleRelative) != 0 && !feats.subgroup_shuffle_relative {
        refl.Free(a)
        fail Missing(feature: Feature.SubgroupShuffleRelative)
    }
    if (refl.subgroup_ops & SubgroupOpClustered) != 0 && !feats.subgroup_clustered {
        refl.Free(a)
        fail Missing(feature: Feature.SubgroupClustered)
    }
    if (refl.subgroup_ops & SubgroupOpQuad) != 0 {
        if !feats.subgroup_quad {
            refl.Free(a)
            fail Missing(feature: Feature.SubgroupQuad)
        }
        if stage == Stage.Vertex && !self.state.Ref().subgroup_quad_all_stages {
            refl.Free(a)
            fail Unsupported
        }
    }
    if refl.subgroup_ops != 0 {
        stage_bit := match stage {
            .Vertex { u32(1) }
            .Fragment { u32(2) }
            .Compute { u32(4) }
        }
        if (self.Limits().subgroup_stages_mask & stage_bit) == 0 {
            refl.Free(a)
            fail Unsupported
        }
    }
    if self.Backend() == Backend.D3d12 {
        if code.dxil.Len() == 0 {
            refl.Free(a)
            fail Unsupported
        }
        CheckDxil(code.dxil, stage) else e {
            refl.Free(a)
            fail e
        }
    }
    nh := self.NativeCreateShader(code, stage, entry, label) else e {
        refl.Free(a)
        fail e
    }
    var ebuf: [128]u8 = [0; 128]
    ebs := entry.AsBytes()
    elen := if ebs.Len() > 128 { 128 } else { ebs.Len() }
    for ei in 0..elen {
        ebuf[ei] = ebs[ei]
    }
    se := ShaderEntry(stage, refl, entry_buf: ebuf, entry_len: elen, native_handle: nh)
    st := self.state.Mut()
    match st.shaders.Alloc(a, se) {
        .Ok(slot, gen_) {
            return Shader(slot, generation: gen_, device: self.serial)
        }
        .Oom(val) {
            val.Free(a)
            st.native.DestroyShader(nh)
            fail OutOfMemory
        }
    }
}

/// Gives the shader back. O(1).
export Shader.Close(self, dev: mut Device) {
    Shader(slot, generation, device) := self
    if device != dev.serial {
        Panic("gpu: a handle closed with another device")
    }
    dev.CloseShaderSlot(slot, generation)
}

Device.CloseShaderSlot(mut self, slot: u32, gen_: u32) {
    st := self.state.Mut()
    if !st.shaders.MarkUserClosed(slot, gen_) {
        return
    }
    lu := st.shaders.LastUse(slot)
    self.QueueOrRelease(DefShader, slot, lu)
}

Device.DestroyShaderSlot(mut self, slot: u32) {
    a := self.heap.Alloc()
    st := self.state.Mut()
    match st.shaders.Release(a, slot) {
        some(e) {
            nh := e.native_handle
            e.Free(a)
            st.native.DestroyShader(nh)
        }
        none {}
    }
}

/// Checks code's SPIR-V by the module-level rules (bounded full walk, the
/// binding convention, no counters or combined samplers, no memory reached
/// but through a binding, the immediates layout) with no device: what
/// tools/gpushaders runs at build time.
/// Uses fixed stack tables (up to 1,024 types, 512 integer constants, 2,048
/// tracked decorations, and 128 globals); for larger shaders use
/// CheckShaderWith.
/// Errors: Invalid(MissingSpirv), Invalid(BadShader), Invalid(ShaderMismatch),
/// Invalid(StageMismatch), Invalid(LimitExceeded), Invalid(UnsignedDxil).
/// O(words + decs log decs); allocates nothing.
export CheckShader(code: ShaderCode, stage: Stage, entry: str): Error!void {
    if code.spirv.Len() == 0 {
        fail Invalid(misuse: Misuse.MissingSpirv, at: -1)
    }
    try CheckSpirv(code.spirv, stage, entry)
    if code.dxil.Len() > 0 {
        try CheckDxil(code.dxil, stage)
    }
}

/// Checks code's SPIR-V by the module-level rules using a temporary sub-arena
/// of a for dynamically grown parser tables (up to 32,768 types, 32,768 integer
/// constants, 131,072 tracked decorations, and 4,096 globals), and checks DXIL
/// when present.
/// Errors: Invalid(MissingSpirv), Invalid(BadShader), Invalid(ShaderMismatch),
/// Invalid(StageMismatch), Invalid(LimitExceeded), Invalid(UnsignedDxil),
/// OutOfMemory.
/// O(words + decs log decs); frees all temporary scratch before returning.
export CheckShaderWith(a: &Arena, code: ShaderCode, stage: Stage, entry: str): Error!void {
    if code.spirv.Len() == 0 {
        fail Invalid(misuse: Misuse.MissingSpirv, at: -1)
    }
    try CheckSpirvWith(a, code.spirv, stage, entry)
    if code.dxil.Len() > 0 {
        try CheckDxil(code.dxil, stage)
    }
}
