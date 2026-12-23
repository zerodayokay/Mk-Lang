[![Mk · Systems code agents can verify](website/src/public/banner.png)](https://zerodayokay.github.io/Mk-Lang/)

<p align="center">
  <a href="https://zerodayokay.github.io/Mk-Lang/"><b>Documentation</b></a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/installation">Install</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/quick-start">Quick start</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/reference/">Reference</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/reference/std/">Standard library</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/reference/kits/">Kits</a>　·　
  <a href="https://zerodayokay.github.io/Mk-Lang/guide/agent-workflow">Agent workflow</a>
</p>

**Mk is a native systems programming language built for both humans and coding agents — targeting both CPUs and GPUs from one codebase.** It compiles straight to native CPU machine code and GPU shaders (SPIR-V 1.6 for Vulkan and HLSL SM 6 / DXIL for Direct3D 12) with no garbage collector, checks ownership and borrowing directly from function signatures, and keeps memory, errors, and side effects explicit.

## A taste of Mk

```mk
import std.json

struct User {
    export name: str
    export role: ?str
    export visits: u32
}

gen json.Codec(User)

Welcome(a: &Arena, raw: str): json.Error!str from a {
    user := try User.ParseJson(a, raw)
    role := user.role else { "guest" }
    return try a.Fmt(
        "hello {name} ({role}), visit #{n}",
        (name: user.name, role, n: user.visits + 1),
    )
}

export Main(sys: &System): json.Error|WriteError!void {
    msg := try Welcome(sys.arena, "{\"name\":\"Ada\",\"role\":\"admin\",\"visits\":41}")
    try sys.Print("{msg}\n", (msg))
}
```

Save as `welcome.mk` and run `mk run welcome.mk`:

```text
hello Ada (admin), visit #42
```

In twenty lines, you can read the entire contract: `gen json.Codec(User)` generates a streaming, zero-tree JSON parser and formatter at compile time; `from a` states that the returned `str` borrows `a` (not `raw`); `json.Error|WriteError!void` declares every failure mode; and nothing allocates or performs I/O without taking an arena or `&System`.

## Why Mk

- **Native GPU programming** — Write `shader compute(X, Y, Z)`, `shader vertex`, `shader fragment`, shared CPU/GPU `gpu` helpers, thread-private `gpu var` globals, and preprocessor-free `gpu.When[Enabled, T]` conditional fields/bindings directly in Mk. `gpu.ShaderOf` compiles kernels straight to SPIR-V 1.6 (Vulkan) and HLSL SM 6 / DXIL (Direct3D 12) with const-generic specialization, compile-time layout and barrier-uniformity checks (`E1301`–`E1306`), reflected bind-group layouts, automatic barriers, bit-exact IEEE-754 `PreciseFma`, portable reductions, and inline hardware ray queries on both Direct3D 12 (DXR Tier 1.1) and Vulkan. ([GPU guide](https://zerodayokay.github.io/Mk-Lang/guide/gpu) · [`std.gpu`](doc/std/gpu.md))
- **Borrowing you can read in the signature** — No lifetime parameters like `'a`. Functions state `from a` when a return value borrows an input and `into dst` when a reference is stored. `Linear` types cannot be silently dropped, and `defer` handles cleanup in scope order. ([Memory model](https://zerodayokay.github.io/Mk-Lang/guide/memory))
- **Explicit memory and effects** — No hidden global allocator and no ambient I/O. Functions take `&Arena`, `&Alloc`, or `Io` when they need them, and `noalloc` / `nosuspend` guarantees are enforced by the compiler.
- **Honest control flow** — Typed error unions (`Error!T`), explicit `try`, local `else` recovery (`val := map.Get(k) else return none`), checked `Zero()` / `..zero` initialization, and linear-safe `..` destructuring. No exceptions, no implicit conversions, no hidden destructors.
- **Compile-time evaluation and metaprogramming** — Call ordinary Mk functions in `const` initializers (lookup tables, target branching, static slices), walk struct fields statically with `for name, value in fields(&x)`, or emit type-checked code with `gen` and `quote` (`derive.Eq`, `json.Codec`, `cli.Args`, `regex.Matcher`) instead of opaque macros. Run `mk expand` or `mk explain-gen` to inspect every generated line. ([Compile-time code](https://zerodayokay.github.io/Mk-Lang/guide/compile-time))
- **Batteries included** — The standard library covers networking, HTTP/1.1–2, QUIC, TLS, WebSockets, JSON, crypto, compression, native GPU/windowing, and freestanding x86-64. First-party offline [Kits](https://zerodayokay.github.io/Mk-Lang/reference/kits/) add PostgreSQL, SQL Server, Redis, SQLite, Regex, Image, Intl, Font, Geometry, and Sandboxing.
- **Built to be queried and verified** — One `mk` binary compiles CPU and GPU code (LLVM 21 or native x86-64 dev backend, plus built-in SPIR-V 1.6 and HLSL/DXIL emitters), formats, auto-fixes, runs an LSP server, answers structured compiler queries (`mk query --json`), and [deterministically explores and replays concurrent task schedules](https://zerodayokay.github.io/Mk-Lang/guide/replay).

## Native GPU programming

Write compute, vertex, and fragment shaders directly in Mk alongside host code, sharing `gpu` math functions and plain data structs between CPU and GPU with zero external shader build scripts.

[**Run Genesis**](Dogfoods/genesis) to see a planet take shape. One Mk function shades both the live window and the exported movie frames.

### Compute shaders & shared CPU/GPU helpers

```mk
import std.gpu

// Runs identically on CPU (in tests or host code) and inside GPU shaders.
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
    cs := gpu.ShaderOf(ScaleBiasCs[64]) // compiled at build time to SPIR-V 1.6 + DXIL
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

### Graphics pipelines & inline hardware ray queries

Vertex inputs (`gpu.Attr[Loc, T]` + `gpu.VertexLayoutOf[V]`), multi-target fragment outputs, `gpu.When[Enabled, T]` conditional bindings & zero-sized struct fields, thread-private `gpu var` arrays, workgroup reductions (`gpu.WorkgroupReduce*`, `gpu.WaveReduce*`), storage/3D textures, indirect draws, and inline hardware ray queries (Direct3D 12 DXR Tier 1.1 & Vulkan) are all first-class in `std.gpu`:

```mk
import std.gpu

struct VertexIn {
    pos: gpu.Attr[0, gpu.Vec3f]
    col: gpu.Attr[1, gpu.Vec4f]
}

struct VsVary {
    col: gpu.Vec4f
}

shader vertex TriVs(v: gpu.Vertex[0, VertexIn], mvp: gpu.Immediate[gpu.Mat4f]): gpu.VertexOut[VsVary] {
    clip := mvp.Get().MulVec(gpu.Vec4f.FromV3(v.val.pos.val, 1.0))
    return gpu.VertexOut[VsVary](pos: clip, out: VsVary(col: v.val.col.val))
}

shader fragment TriFs(vary: VsVary): gpu.Vec4f {
    return vary.col
}

shader compute(64, 1, 1) TraceShadows(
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
```

### How it builds and what the compiler verifies

- **Zero external shader pipeline required for Vulkan.** `mk` emits SPIR-V 1.6 natively in Go. On Windows (or whenever `dxc` is installed via `--dxc`, `MK_DXC`, Windows SDK, or `PATH`), `mk` also emits HLSL SM 6.0/6.2/6.5 and compiles signed DXIL for Direct3D 12; pass `--require-dxil` to require DXIL in CI.
- **Inspect generated GPU artifacts.** Run `mk build --emit-gpu out/` (or `mk run` / `mk test`) to dump `.spv`, `.spvasm`, `.hlsl`, `.dxil` and `.gpuir` files where available.
- **Compile-time safety across CPU and GPU.** `mk` rejects implicit padding across `BytesOf` / `SliceBytes` / `VertexLayoutOf` (`E1302`), duplicate or invalid `(group, binding)` slots (`E1303`), recursion (`E1304`), and divergent workgroup barriers (`E1305`), infers minimal required hardware capabilities via `CompiledShader.RequiredFeatures()`, inserts Vulkan/D3D12 barriers automatically, and enforces linear cleanup of every GPU handle. Existing HLSL `ShaderCode` blobs work side by side for incremental migration.
- **GPU documentation:** [GPU programming guide](https://zerodayokay.github.io/Mk-Lang/guide/gpu) · [`std.gpu` reference](doc/std/gpu.md) ([online](https://zerodayokay.github.io/Mk-Lang/reference/std/gpu)) · [Language rules (`shader` / `gpu`)](doc/reference.md#gpu-shaders-and-helpers) · [GPU error codes (`E1301`–`E1306`)](doc/errors.md) · [CLI flags (`--emit-gpu`, `--dxc`, `--require-dxil`)](doc/tools.md)

## Install

<a id="install"></a>
<a id="building-from-source"></a>
<a id="platforms"></a>

Signed release bundles include `mk`, LLVM 21, kits, and offline docs.

**Linux and macOS (Apple silicon):**

```sh
curl -fsSL https://github.com/zerodayokay/Mk-Lang/releases/latest/download/install.sh | sh
```

**Windows (PowerShell):**

```powershell
irm https://github.com/zerodayokay/Mk-Lang/releases/latest/download/install.ps1 | iex
```

Supports Windows (x86-64), Linux (x86-64, AArch64), macOS (Apple silicon; Intel Macs [build from source](https://zerodayokay.github.io/Mk-Lang/guide/installation#building-from-source)), and freestanding x86-64. See [Installation](https://zerodayokay.github.io/Mk-Lang/guide/installation) for manual builds (`Go 1.27+`, `LLVM 21+`) and platform notes.

## One toolchain

<a id="editor-support"></a>

| Command | What it does |
| --- | --- |
| `mk run file.mk` | Compile and run a file or package |
| `mk build --release` | Build an optimized native binary (with ThinLTO, optional PGO, and `--emit-gpu` / `--require-dxil` for GPU shaders) |
| `mk test` | Run unit tests, property tests, fuzzing, or deterministic schedule exploration |
| `mk fmt` / `mk fix` | Format code canonically and apply compiler-proven fixes |
| `mk expand` / `mk explain-gen` | Print generated code or trace where any generated method came from |
| `mk query` | Ask the compiler about types, effects, borrows, or generated code (`--json` for agents) |
| `mk lsp` | Built-in language server for [VS Code, Neovim, Helix, Emacs, and more](https://zerodayokay.github.io/Mk-Lang/tools/editors) |

## Documentation

- [Quick start](https://zerodayokay.github.io/Mk-Lang/guide/quick-start) and [Language guide](https://zerodayokay.github.io/Mk-Lang/guide/)
- [GPU programming guide](https://zerodayokay.github.io/Mk-Lang/guide/gpu) and [`std.gpu` reference](doc/std/gpu.md) ([online](https://zerodayokay.github.io/Mk-Lang/reference/std/gpu))
- [Language reference](https://zerodayokay.github.io/Mk-Lang/reference/) and [Standard library](https://zerodayokay.github.io/Mk-Lang/reference/std/)
- [First-party Kits](https://zerodayokay.github.io/Mk-Lang/reference/kits/) (PostgreSQL, SQL Server, Redis, SQLite, Regex, Image, Intl, Sandbox)
- [Complete programs](https://zerodayokay.github.io/Mk-Lang/examples/programs) and [24 dogfood applications](Dogfoods/README.md)
- [Agent workflow](https://zerodayokay.github.io/Mk-Lang/guide/agent-workflow) and [`llms.txt`](https://zerodayokay.github.io/Mk-Lang/llms.txt) (Markdown editions for coding agents)

## Contributing

[Build and test the compiler](CONTRIBUTING.md) · [Changelog](CHANGELOG.md) · [Report a security issue](SECURITY.md) · [MIT license](LICENSE)
