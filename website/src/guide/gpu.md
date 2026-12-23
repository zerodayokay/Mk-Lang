---
description: Write compute, vertex, and fragment shaders directly in Mk with shared CPU/GPU helpers, compile-time layout and uniformity checks, SPIR-V 1.6 and DXIL output, and linear GPU resource safety.
---

# GPU programming

Mk compiles shaders natively alongside CPU code. Mark shared helper functions with `gpu` and shader entry points with `shader compute(X, Y, Z)`, `shader vertex`, or `shader fragment`, then compile them at build time with `gpu.ShaderOf(Fn)`.

The compiler emits SPIR-V 1.6 directly in Go (for Vulkan) and HLSL SM 6.0/6.2/6.5 compiled to signed DXIL via `dxc` (for Direct3D 12). There is no external shader language to maintain, no duplicated struct definitions, and no runtime shader compiler.

## Genesis

![A blue planet with oceans and clouds, seen through a ring of debris](/genesis.webp)

[Genesis](https://github.com/zerodayokay/Mk-Lang/tree/main/Dogfoods/genesis) uses one pixel function for a live fragment shader and a compute shader that exports frames. From the root of a Mk source checkout, run these commands in PowerShell on Windows with a Vulkan 1.3 driver.

```powershell
mk build --release -o genesis.exe ./Dogfoods/genesis
.\genesis.exe live vulkan
.\genesis.exe still planet.png 1920 1000 vulkan
```

Use Space to pause, the arrow keys to seek and Escape to close. For Direct3D 12, build with `--require-dxil` and select `d3d12` instead. The compiler needs DXC for that build.

## Compute shaders and shared CPU/GPU helpers

A `gpu` function runs identically on the host CPU (for unit tests and reference checks) and inside GPU shaders. Shaders support const-generic specialization so workgroup dimensions and tile sizes stay type-safe:

```mk
// verdict: ok
import std.gpu

gpu ScaleBias(x: f32, scale: f32, bias: f32): f32 {
    return x * scale + bias
}

struct ScaleParams {
    scale: f32
    bias: f32
    count: u32
    pad: u32
}

shader compute(W, 1, 1) ScaleBiasCs[const W: int](
    gid: gpu.GlobalId,
    params: gpu.Immediate[ScaleParams],
    src: gpu.Storage[0, 0, f32],
    dst: gpu.StorageMut[0, 1, f32],
) {
    i := gid.xyz.x
    p := params.Get()
    if i < p.count {
        dst[i] = ScaleBias(src[i], p.scale, p.bias)
    }
}

RunScale(a: &Arena, io: Io, dev: mut gpu.Device, input: []f32): gpu.Error![]f32 from a {
    cs := gpu.ShaderOf(ScaleBiasCs[64])
    var su := gpu.NoBufferUsage
    su.storage = true
    su.copy_dst = true
    su.copy_src = true
    in_buf := try dev.NewTypedBuffer[f32](input.Len(), su, "in")
    defer in_buf.Close(dev)
    out_buf := try dev.NewTypedBuffer[f32](input.Len(), su, "out")
    defer out_buf.Close(dev)
    try dev.WriteTyped(&in_buf, 0, input)

    vis := gpu.Visibility(vertex: false, fragment: false, compute: true)
    bgl := try dev.NewBindGroupLayoutFrom(&cs, 0, vis, "scale_bgl")
    defer bgl.Close(dev)
    groups := [&bgl]
    k := try dev.NewKernel(io, &cs, groups[..], "scale_kernel")
    defer k.Close(dev)
    binds := [
        gpu.BindEntry(binding: 0, bound: in_buf.Bound()),
        gpu.BindEntry(binding: 1, bound: out_buf.Bound()),
    ]
    bg := try dev.NewBindGroup(&bgl, binds[..], "scale_bg")
    defer bg.Close(dev)

    var enc := try dev.Encoder("scale")
    onerr enc.Abandon()
    var cp := enc.ComputePass("scale_pass")
    cp.SetKernel(&k)
    var no_dyn: [0]u32 = []
    cp.SetBindGroup(0, &bg, no_dyn[..])
    p := ScaleParams(scale: 2.0, bias: 1.0, count: Cast[u32](input.Len()), pad: 0)
    cp.SetImmediateTyped(&p)
    cp.DispatchFor(&k, input.Len(), 1, 1)
    cp.End()
    try enc.Submit()

    out := a.Slice[f32](input.Len()) else { fail OutOfMemory }
    try dev.ReadTyped(io, &out_buf, 0, out)
    return out[..]
}
```

- **Reflected layouts.** `Device.NewBindGroupLayoutFrom(&cs, 0, vis, ...)` and `Device.NewKernel(...)` derive bind-group and pipeline layouts straight from the shader's parameters (`Storage[group, binding, T]`, `Uniform`, `Immediate`, textures, samplers, and `AccelStruct`).
- **Automatic barriers.** `std.gpu` tracks every buffer and texture subresource across compute passes, render passes, copies, and indirect draws and inserts Vulkan and D3D12 barriers automatically.
- **Linear handle safety.** Buffers, textures, views, bind groups, pipelines, kernels, and encoders are linear values: forgetting to close a resource or closing the device before its resources fails to compile (`E0402`).

## Vertex and fragment shaders

Define vertex attributes with `gpu.Attr[Loc, T]`, derive the host-side `VertexLayout` with `gpu.VertexLayoutOf[V]`, and pass varyings (including `gpu.Flat[T]` for integer interpolation) from `shader vertex` to `shader fragment`:

```mk
// verdict: ok
import std.gpu

struct VertexIn {
    pos: gpu.Attr[0, gpu.Vec3f]
    col: gpu.Attr[1, gpu.Vec4f]
}

struct VsVary {
    col: gpu.Vec4f
}

shader vertex TriVs(
    v: gpu.Vertex[0, VertexIn],
    mvp: gpu.Immediate[gpu.Mat4f],
): gpu.VertexOut[VsVary] {
    clip := mvp.Get().MulVec(gpu.Vec4f.FromV3(v.val.pos.val, 1.0))
    return gpu.VertexOut[VsVary](pos: clip, out: VsVary(col: v.val.col.val))
}

shader fragment TriFs(vary: VsVary): gpu.Vec4f {
    return vary.col
}

MakeTriPipeline(io: Io, dev: mut gpu.Device): gpu.Error!gpu.RenderPipeline {
    vs_cs := gpu.ShaderOf(TriVs)
    fs_cs := gpu.ShaderOf(TriFs)
    vs := try dev.NewShaderFrom(&vs_cs, "tri_vs")
    defer vs.Close(dev)
    fs := try dev.NewShaderFrom(&fs_cs, "tri_fs")
    defer fs.Close(dev)

    var no_groups: [0]&gpu.BindGroupLayout = []
    layout := try dev.NewPipelineLayout(no_groups[..], int(vs_cs.immediate_size), "tri_pl")
    defer layout.Close(dev)

    vbufs := [gpu.VertexLayoutOf[VertexIn](gpu.StepMode.Vertex)]
    targets := [gpu.ColorOf(gpu.TextureFormat.Rgba8Unorm)]
    var pd := gpu.DefaultRenderPipeline
    pd.vertex_layouts = vbufs[..]
    pd.targets = targets[..]
    return try dev.NewRenderPipeline(io, &layout, &vs, some(&fs), pd)
}
```

Multiple color targets (`gpu.FragOut2`..`FragOut4`), explicit fragment depth (`gpu.FragDepth`), integer render targets, `gpu.VertexId` / `gpu.InstanceId`, storage textures (`gpu.StorageTex2D*`, `gpu.StorageTex3D*`), 3D textures (`gpu.Texture3D`), and indirect draw/dispatch (`DrawIndirect`, `DrawIndexedIndirect`, `DispatchIndirect`) follow the same model.

## Workgroup memory, portable reductions, and ray queries

- **Portable reductions.** `std.gpu` ships `WorkgroupReduceAddF32`, `WorkgroupReduceAddU32`, `WorkgroupReduceMinF32`, `WorkgroupReduceMaxF32`, `WorkgroupReduceMaxU32`, and multi-stage `WaveReduce*` primitives that handle varying subgroup widths, partial waves, and non-power-of-two workgroups safely.
- **Inline hardware ray queries.** Compute shaders can bind a `gpu.AccelStruct[G, B]` and run `scene.TraceNearest`, `scene.TraceAny`, or a `gpu.RayQuery.TraceInline` candidate-inspection loop with masks, barycentrics, front-face checks, and 3x4 instance transforms:

```mk
// verdict: ok
import std.gpu

shader compute(64, 1, 1) TraceShadowCs(
    gid: gpu.GlobalId,
    scene: gpu.AccelStruct[0, 0],
    rays: gpu.Storage[0, 1, gpu.RayDesc],
    lit: gpu.StorageMut[0, 2, u32],
) {
    i := gid.X()
    if i < rays.Len() {
        hit := scene.TraceNearest(rays[i], 0xFF, gpu.RayFlagNone)
        lit[i] = if hit.found { 0 } else { 1 }
    }
}

RequiresRayQuery(): bool {
    cs := gpu.ShaderOf(TraceShadowCs)
    return cs.RequiredFeatures().ray_query
}
```

- **Minimal capability inference.** Every `CompiledShader` computes `RequiredFeatures()` (`shader_f16`, `storage_16bit`, `float32_inf_nan`, `ray_query`, and individual subgroup operation classes) so shaders that stay on the baseline never require advanced hardware features.

## Conditional specialization (`gpu.When`) and thread-private state (`gpu var`)

Instead of a C preprocessor, Mk specializes both struct layouts and shader bindings with const-generic `bool` parameters and `gpu.When[const Enabled: bool, T]`. Disabled fields occupy zero bytes on both CPU and GPU, and disabled bindings are omitted from reflection, capabilities and generated shader interfaces. Module-level mutable thread-private arrays use `gpu var` (lowered to SPIR-V `StorageClass.Private` and HLSL file-scope `static`, forbidden from CPU code with `E1301`):

```mk
// verdict: ok
import std.gpu

gpu var Scratch: [8]f32 = [0.0; 8]

struct PixelRec[const WithExtra: bool] {
    base: gpu.Vec4f
    extra: gpu.When[WithExtra, gpu.Vec4f]
}

shader compute(64, 1, 1) ShadeCs[const WithExtra: bool](
    gid: gpu.GlobalId,
    extra_buf: gpu.When[WithExtra, gpu.Storage[0, 1, gpu.Vec4f]],
    out: gpu.StorageMut[0, 0, PixelRec[WithExtra]],
) {
    i := gid.X()
    slot := i & 7
    Scratch[slot] = 1.0
    var rec := Zero[PixelRec[WithExtra]]()
    rec.base = gpu.V4(Scratch[slot], 0.0, 0.0, 1.0)
    if WithExtra {
        rec.extra.Set(extra_buf.Get()[i])
    }
    out[i] = rec
}

CompiledPair(): (plain: gpu.CompiledShader, full: gpu.CompiledShader) {
    return (plain: gpu.ShaderOf(ShadeCs[false]), full: gpu.ShaderOf(ShadeCs[true]))
}
```

## What the compiler checks (`E1301`–`E1306`)

Mk catches GPU-specific mistakes before anything reaches a graphics driver:

| Code | Name | Catches |
|---|---|---|
| `E1301` | `gpu-unsupported` | Calling a host-only function, accessing `gpu var` from CPU, 64-bit scalars (`f64`, `int`, `u64`), heap allocation, error unions, `Panic`/`Assert`, `unsafe`, `defer`, or references in GPU code |
| `E1302` | `gpu-layout` | Implicit padding, misaligned strides, or invalid formats across `BytesOf`, `SliceBytes`, `VertexLayoutOf`, `Uniform`, `Storage`, or `Immediate` |
| `E1303` | `gpu-binding` | Duplicate or out-of-range `(group, binding)` slots, writable storage in vertex/fragment shaders, or compute workgroup sizes past `1024` |
| `E1304` | `gpu-recursion` | Direct or mutual recursion in a `gpu` or `shader` call graph |
| `E1305` | `gpu-barrier-divergence` | A `WorkgroupBarrier` or `StorageBarrier` reached under non-uniform control flow |
| `E1306` | `gpu-compile` | Backend shader compilation limits or missing `dxc` when `--require-dxil` is passed |

For example, passing a padded struct to `gpu.BytesOf` is rejected at compile time:

```mk
// verdict: reject E1302
import std.gpu

struct Padded {
    tag: u8
    val: u32
}

AsBytes(p: &Padded): []u8 from p {
    return gpu.BytesOf(p) // <- E1302
}
```

## Building, inspecting, and migrating incrementally

```sh
mk run app.mk                       # compile CPU + SPIR-V 1.6 (+ DXIL via dxc) and run
mk build --emit-gpu out/            # dump .spv, .spvasm, .hlsl, .dxil and .gpuir
mk build --dxc path/to/dxc --require-dxil   # require signed DXIL output (for CI)
```

- **Incremental adoption.** Native `CompiledShader` values expose `.code: gpu.ShaderCode`, so you can pass them straight into existing `Device.NewShader` calls and migrate one kernel at a time beside precompiled HLSL shaders.
- **Full cross-backend parity.** Direct3D 12 (DXR Tier 1.1) and Vulkan both support native inline `RayQuery`, `gpu.NumWorkgroups` (direct and indirect dispatch), bit-exact single-rounding IEEE-754 `gpu.PreciseFma`, `gpu.When` specialization, `gpu var` thread-private globals, and dynamic SPIR-V validation (`Device.NewShader` and `CheckShaderWith`) for large production shaders. Dedicated ray-tracing pipeline stages remain future work.

## Where to go next

- [`std.gpu` reference](/reference/std/gpu) — full host and shader API, examples, and backend requirements
- [Language reference: GPU shaders and helpers](/reference/language/declarations#gpu-shaders-and-helpers) — exact language rules for `gpu` and `shader`
- [Error codes](/reference/errors) — `E1301`–`E1306` details and `mk explain`
- [The `mk` command](/tools/) — `--emit-gpu`, `--dxc`, and `--require-dxil` flags
