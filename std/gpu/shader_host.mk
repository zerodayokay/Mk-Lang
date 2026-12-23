// Why: native Mk shaders carry static reflection metadata (`CompiledShader`)
// and typed plain-data buffers; host helpers eliminate boilerplate bind group
// layouts, typed buffer uploads/readbacks, and compute kernel dispatch math
// while preserving std.gpu's linear ownership and validation guarantees.
//
// What: `ShaderBindingInfo.ToLayoutEntry`, `CompiledShader.RequiredFeatures`,
// `Features.Merge`, `Device.NewShaderFrom`, `Device.NewBindGroupLayoutFrom`,
// `TypedBuffer[T]`, `Kernel`, and `ComputePass`/`RenderPass` typed helpers.
//
// How: builds `LayoutEntry` arrays on the stack with zero heap allocation,
// wraps `Buffer` and `ComputePipeline`+`PipelineLayout` in linear structs,
// and delegates directly to `Device`, `Encoder`, and `ComputePass` methods.

/// Converts this reflected shader binding into a `LayoutEntry` with stage
/// visibility `vis`. O(1).
export ShaderBindingInfo.ToLayoutEntry(&self, vis: Visibility): LayoutEntry {
    kind := if self.kind == ShaderBindUniform {
        BindingKind.Uniform(dynamic: self.dynamic, min_size: int(self.min_size))
    } else if self.kind == ShaderBindStorage {
        BindingKind.Storage(
            read_only: self.read_only,
            min_size: int(self.min_size),
            stride: int(self.stride),
        )
    } else if self.kind == ShaderBindTexture {
        BindingKind.Texture(
            sample: self.sample_type,
            dimension: self.dimension,
            multisampled: self.multisampled,
        )
    } else if self.kind == ShaderBindSampler {
        BindingKind.Sampler(comparison: self.comparison)
    } else if self.kind == ShaderBindTopLevel {
        BindingKind.TopLevel
    } else {
        BindingKind.StorageTexture(
            format: self.storage_format,
            dimension: self.dimension,
            read_only: self.read_only,
        )
    }
    return LayoutEntry(binding: int(self.binding), visibility: vis, kind)
}

/// Returns the minimal `Features` mask required to load this compiled shader.
/// Callers can combine masks from several shaders with `Features.Merge` before
/// calling `gpu.Open`. O(1).
export CompiledShader.RequiredFeatures(&self): Features {
    var f := NoFeatures
    f.ray_query = self.uses_ray_query
    f.float32_inf_nan = self.uses_inf_nan
    f.shader_f16 = self.uses_f16_arith
    f.storage_16bit = self.uses_f16_storage || self.uses_f16_uniform
    f.subgroup_basic = (self.subgroup_ops & SubgroupOpBasic) != 0
    f.subgroup_vote = (self.subgroup_ops & SubgroupOpVote) != 0
    f.subgroup_arithmetic = (self.subgroup_ops & SubgroupOpArithmetic) != 0
    f.subgroup_ballot = (self.subgroup_ops & SubgroupOpBallot) != 0
    f.subgroup_shuffle = (self.subgroup_ops & SubgroupOpShuffle) != 0
    f.subgroup_shuffle_relative = (self.subgroup_ops & SubgroupOpShuffleRelative) != 0
    f.subgroup_clustered = (self.subgroup_ops & SubgroupOpClustered) != 0
    f.subgroup_quad = (self.subgroup_ops & SubgroupOpQuad) != 0
    return f
}

/// Returns the union (logical OR) of two optional feature sets. O(1).
export Features.Merge(&self, other: Features): Features {
    var out := *self
    out.texture_compression_bc = out.texture_compression_bc || other.texture_compression_bc
    out.depth_clip_control = out.depth_clip_control || other.depth_clip_control
    out.float32_filterable = out.float32_filterable || other.float32_filterable
    out.sampler_anisotropy = out.sampler_anisotropy || other.sampler_anisotropy
    out.ray_query = out.ray_query || other.ray_query
    out.float32_inf_nan = out.float32_inf_nan || other.float32_inf_nan
    out.shared_buffers = out.shared_buffers || other.shared_buffers
    out.shader_f16 = out.shader_f16 || other.shader_f16
    out.storage_16bit = out.storage_16bit || other.storage_16bit
    out.subgroup_basic = out.subgroup_basic || other.subgroup_basic
    out.subgroup_vote = out.subgroup_vote || other.subgroup_vote
    out.subgroup_arithmetic = out.subgroup_arithmetic || other.subgroup_arithmetic
    out.subgroup_ballot = out.subgroup_ballot || other.subgroup_ballot
    out.subgroup_shuffle = out.subgroup_shuffle || other.subgroup_shuffle
    out.subgroup_shuffle_relative = out.subgroup_shuffle_relative || other.subgroup_shuffle_relative
    out.subgroup_clustered = out.subgroup_clustered || other.subgroup_clustered
    out.subgroup_quad = out.subgroup_quad || other.subgroup_quad
    return out
}

/// Creates a `Shader` from a compiler-built `CompiledShader`, additionally
/// checking its static workgroup shared-memory budget against `DeviceLimits`.
export Device.NewShaderFrom(mut self, s: &CompiledShader, label: str): Error!Shader {
    try self.CheckAlive()
    if int(s.workgroup_bytes) > self.Limits().max_workgroup_storage {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
    return try self.NewShader(s.code, s.stage, s.entry, label)
}

/// Derives a `BindGroupLayout` for descriptor set `group` from `s`'s static
/// reflection with stage visibility `vis`. Zero heap allocations beyond the
/// layout itself.
export Device.NewBindGroupLayoutFrom(
    mut self,
    s: &CompiledShader,
    group: int,
    vis: Visibility,
    label: str,
): Error!BindGroupLayout {
    try self.CheckAlive()
    var entries: [16]LayoutEntry = [LayoutEntry(
        binding: 0,
        visibility: vis,
        kind: BindingKind.TopLevel,
    ); 16]
    var cnt := 0
    for i in 0..s.bindings.Len() {
        b := &s.bindings[i]
        if int(b.group) == group {
            if cnt >= 16 {
                fail Invalid(misuse: Misuse.LimitExceeded, at: i)
            }
            entries[cnt] = b.ToLayoutEntry(vis)
            cnt += 1
        }
    }
    return try self.NewBindGroupLayout(entries[0..cnt], label)
}

/// A typed GPU buffer of `len` elements of plain type `T`. Linear: end it with
/// `Close(mut dev)`.
export linear struct TypedBuffer[T: Plain] {
    buf: Buffer
    len: int
    stride: int
}

/// Allocates a zeroed typed GPU buffer for `len` elements of `T`.
export Device.NewTypedBuffer[T: Plain](
    mut self,
    len: int,
    usage: BufferUsage,
    label: str,
): Error!TypedBuffer[T] {
    stride := SizeOf[T]()
    if len <= 0 || stride <= 0 {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
    if len > self.Limits().max_buffer_size / stride {
        fail Invalid(misuse: Misuse.LimitExceeded, at: -1)
    }
    buf := try self.NewBuffer(len * stride, usage, label)
    return TypedBuffer[T](buf, len, stride)
}

/// Allocates a typed GPU buffer (adding `copy_dst`) and stages `xs` into it.
export Device.UploadTyped[T: Plain](
    mut self,
    xs: []T,
    usage: BufferUsage,
    label: str,
): Error!TypedBuffer[T] {
    var u := usage
    u.copy_dst = true
    tb := try self.NewTypedBuffer[T](xs.Len(), u, label)
    onerr tb.Close(self)
    try self.WriteBuffer(&tb.buf, 0, SliceBytes(xs))
    return tb
}

/// Stages `xs` into `dst` starting at element `elem_offset`.
export Device.WriteTyped[T: Plain](
    mut self,
    dst: &TypedBuffer[T],
    elem_offset: int,
    xs: []T,
): Error!void {
    if elem_offset < 0 || elem_offset > dst.len || xs.Len() > dst.len - elem_offset {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
    try self.WriteBuffer(&dst.buf, elem_offset * dst.stride, SliceBytes(xs))
}

/// Reads `dst.Len()` elements from `src` starting at `elem_offset` into `dst`,
/// using a temporary staging buffer and waiting for GPU completion. `src` must
/// have `BufferUsage.copy_src`.
export Device.ReadTyped[T: Plain](
    mut self,
    io: Io,
    src: &TypedBuffer[T],
    elem_offset: int,
    dst: mut []T,
): Error!void {
    try self.CheckAlive()
    count := dst.Len()
    if elem_offset < 0 || elem_offset > src.len || count > src.len - elem_offset {
        fail Invalid(misuse: Misuse.RangeOutOfBounds, at: -1)
    }
    if count == 0 {
        return
    }
    byte_len := count * src.stride
    var ru := NoBufferUsage
    ru.copy_dst = true
    ru.map_read = true
    rb := try self.NewBuffer(byte_len, ru, "ReadTyped.staging")
    onerr rb.Close(self)
    var enc := try self.Encoder("ReadTyped.copy")
    onerr enc.Abandon()
    enc.CopyBuffer(&src.buf, elem_offset * src.stride, &rb, 0, byte_len)
    try enc.Submit()
    mapped := try self.MapRead(io, &rb, 0, byte_len)
    SliceBytesMut(dst).CopyFrom(mapped.Bytes())
    mapped.Unmap()
    rb.Close(self)
}

/// Number of `T` elements in this buffer. O(1).
export TypedBuffer[T].Len(&self): int {
    return self.len
}

/// Total byte size of this buffer. O(1).
export TypedBuffer[T].ByteSize(&self): int {
    return self.len * self.stride
}

/// Underlying `Buffer` handle. O(1).
export TypedBuffer[T].Buffer(&self): &Buffer from self {
    return &self.buf
}

/// Returns a `Bound.Buffer` covering the entire typed buffer. O(1).
export TypedBuffer[T].Bound(&self): Bound from self {
    return Bound.Buffer(b: &self.buf, offset: 0, size: self.len * self.stride)
}

/// Releases the underlying buffer on `dev`. O(1).
export TypedBuffer[T].Close(self, dev: mut Device) {
    TypedBuffer(buf, ..) := self
    buf.Close(dev)
}

/// A compiled compute kernel bundling its `PipelineLayout`, `ComputePipeline`,
/// and declared workgroup dimensions. Linear: end it with `Close(mut dev)`.
export linear struct Kernel {
    pipe: ComputePipeline
    layout: PipelineLayout
    export workgroup_size: [3]u32
}

/// Builds a compute `Kernel` directly from a `CompiledShader` and its bind
/// group layouts. Closes the intermediate `Shader` handle automatically.
export Device.NewKernel(
    mut self,
    io: Io,
    s: &CompiledShader,
    groups: []&BindGroupLayout,
    label: str,
): Error!Kernel {
    if s.stage != Stage.Compute {
        fail Invalid(misuse: Misuse.StageMismatch, at: -1)
    }
    sh := try self.NewShaderFrom(s, label)
    onerr sh.Close(self)
    pl := try self.NewPipelineLayout(groups, int(s.immediate_size), label)
    onerr pl.Close(self)
    pipe := try self.NewComputePipeline(io, &pl, &sh, label)
    sh.Close(self)
    return Kernel(pipe, layout: pl, workgroup_size: s.workgroup_size)
}

/// Releases the compute pipeline and pipeline layout on `dev`. O(1).
export Kernel.Close(self, dev: mut Device) {
    Kernel(pipe, layout, ..) := self
    pipe.Close(dev)
    layout.Close(dev)
}

/// Binds `k`'s compute pipeline on this compute pass. O(1).
export ComputePass.SetKernel(mut self, k: &Kernel) {
    self.SetPipeline(&k.pipe)
}

/// Uploads a plain zero-padded immediate struct at offset 0 of a compute pass.
export ComputePass.SetImmediateTyped[T: Plain](mut self, v: &T) {
    self.SetImmediates(0, BytesOf(v))
}

/// Uploads a plain zero-padded immediate struct at offset 0 of a render pass.
export RenderPass.SetImmediateTyped[T: Plain](mut self, v: &T) {
    self.SetImmediates(0, BytesOf(v))
}

/// Dispatches enough workgroups to cover `nx` × `ny` × `nz` invocations,
/// rounding each dimension up by `k.workgroup_size`. Does nothing if any
/// dimension is <= 0.
export ComputePass.DispatchFor(mut self, k: &Kernel, nx: int, ny: int, nz: int) {
    if nx <= 0 || ny <= 0 || nz <= 0 {
        return
    }
    wx := int(k.workgroup_size[0])
    wy := int(k.workgroup_size[1])
    wz := int(k.workgroup_size[2])
    if wx <= 0 || wy <= 0 || wz <= 0 {
        return
    }
    gx := (nx - 1) / wx + 1
    gy := (ny - 1) / wy + 1
    gz := (nz - 1) / wz + 1
    self.Dispatch(gx, gy, gz)
}
