# std.gpu

`std.gpu` draws and computes on a graphics card through Direct3D 12 or Vulkan behind one API: devices, buffers, textures, samplers, bind groups, render and compute pipelines, a command encoder with render and compute passes, swapchains that present into a `std.window` window, and readback. Every device object is a linear handle closed on the device that made it, so a leak or a double close does not compile. Misuse a GPU would not catch, such as a draw with no pipeline or a binding that does not match its layout, is caught before anything reaches the driver and reported as `Invalid` with what was wrong. The module is Experimental: its API may change before it is stabilised.

Read the [library guide](README.md) first, and [std.window](window.md) for windows.

```mk
// verdict: parse
import std.gpu
```

## Contents

- [The main pieces](#the-main-pieces)
- [Requirements](#requirements)
- [Objects and their lifetimes](#objects-and-their-lifetimes)
- [Recording and submitting](#recording-and-submitting)
- [Tracing rays](#tracing-rays)
- [Presenting to a window](#presenting-to-a-window)
- [Sharing a buffer between two devices](#sharing-a-buffer-between-two-devices)
- [Compiling shaders](#compiling-shaders)
  - [Native Mk shaders](#native-mk-shaders)
- [The renderer pattern: pass fields, not self](#the-renderer-pattern-pass-fields-not-self)
- [Debugging](#debugging)
- [Errors](#errors)
- [Examples](#examples): [a native Mk compute kernel](#a-native-mk-compute-kernel), [native Mk vertex and fragment shaders](#native-mk-vertex-and-fragment-shaders), [native Mk inline hardware ray query](#native-mk-inline-hardware-ray-query), [render offscreen and read back](#render-offscreen-and-read-back), [a compute pass](#a-compute-pass), [build a scene for rays](#build-a-scene-for-rays), [hand pictures to another device](#hand-pictures-to-another-device), [a window's frame loop](#a-windows-frame-loop), [refused at compile time](#refused-at-compile-time)
- [API](#api)

## The main pieces

| Task | Use |
|---|---|
| Find and open an adapter | `Adapters`, `Open` with `DeviceOptions` (`DefaultDeviceOptions`) |
| Make memory | `Device.NewBuffer` with `BufferUsage`, `Device.NewTexture` with `TextureDesc`, `Device.NewView`, `Device.NewSampler` |
| Fill and read memory | `Device.WriteBuffer`, `Device.WriteTexture`, `Device.ReadTexture`, `Device.MapRead` and `Device.MapWrite` on staging buffers |
| Describe what shaders see | `Device.NewBindGroupLayout`, `Device.NewPipelineLayout`, `Device.NewBindGroup` |
| Load and check shaders | Native Mk `shader compute/vertex/fragment` + `gpu.ShaderOf` + `Device.NewShaderFrom` / `Device.NewKernel`, or external HLSL `ShaderCode` + `CheckShader` + `Device.NewShader` |
| Typed buffers and layouts | `Device.NewTypedBuffer`, `TypedBuffer[T]`, `Device.WriteTyped`, `Device.ReadTyped`, `BytesOf`, `SliceBytes`, `SliceBytesMut`, `VertexLayoutOf[V]`, `NewBindGroupLayoutFrom`, `NewKernel` |
| Make pipelines | `Device.NewRenderPipeline` with `RenderPipelineDesc` (`DefaultRenderPipeline`), `Device.NewComputePipeline` |
| Record work | `Device.Encoder`, `Encoder.RenderPass`, `Encoder.ComputePass`, the copy calls, `Encoder.Submit` |
| Trace rays in compute | `Device.NewBottomLevel`, `Device.NewTopLevel`, `Encoder.BuildBottomLevel`, `Encoder.UpdateBottomLevel`, `Encoder.BuildTopLevel`, `Bound.TopLevel` |
| Show frames in a window | `Device.NewSwapchain`, `Device.Acquire`, `Device.Present`, `Device.Resize` |
| Hand results to a second device | `Device.NewSharedBuffer`, `SharedWriter`, `SharedKey`, `Device.OpenSharedBuffer`, `SharedReader` |
| Stay in a memory budget | `Device.Memory` (`DeviceMemory`, `MemoryUse`) |
| Find mistakes | `DebugMode`, `Device.TakeMessages`, `Device.Close`'s `Leaks`, debug groups |

## Requirements

- **Targets.** Direct3D 12 runs on x86-64 Windows. Vulkan runs on x86-64 Windows, x86-64 and AArch64 Linux, and x86-64 and AArch64 macOS. A program can check for a supported adapter and continue without GPU access.
- **Direct3D 12.** An adapter at feature level 11_0 or higher. WARP, the software adapter Windows ships, is always present: `DeviceOptions.software = true` picks it, which is how tests and machines without a GPU run. `Backend.Auto` tries Direct3D 12 first.
- **Vulkan.** Install a Vulkan 1.3 loader and driver. Windows loads `vulkan-1.dll`. Linux uses `libvulkan.so.1` and a glibc executable built with `pkg.Link(name: "libc.so.6", kind: "dynamic", path: "", target: "x86_64-linux")` or the AArch64 equivalent. macOS uses `libvulkan.1.dylib` and a Vulkan 1.3-capable MoltenVK ICD on a Metal-capable host. On macOS, `MK_VULKAN_LIBRARY` can point to an absolute loader path. Make that same loader discoverable to GLFW when presenting a window. [MoltenVK installation](https://github.com/KhronosGroup/MoltenVK#using-the-vulkan-sdk)
- **Windowed Vulkan.** Install GLFW 3 on Linux or macOS. On Linux, GLFW uses the available X11 or Wayland backend. On macOS, it creates the Metal-backed window surface. Offscreen rendering needs only the Vulkan loader and driver. [GLFW platform support](https://www.glfw.org/docs/latest/compat_guide.html)
- **Ray queries.** `Features.ray_query` needs either Direct3D 12 with DXR Tier 1.1 (`ID3D12Device5` and `ID3D12GraphicsCommandList4`) or Vulkan with `VK_KHR_acceleration_structure`, `VK_KHR_ray_query` and `VK_KHR_deferred_host_operations`. `AdapterInfo.features` tells whether an adapter has them (WARP reports `false`).
- **Shared buffers.** `Features.shared_buffers` needs Vulkan and a driver with `VK_KHR_external_memory_win32` on Windows or `VK_KHR_external_memory_fd` on Linux. `AdapterInfo.features` tells whether an adapter has them. Direct3D 12 and macOS report the feature as missing.
- **Versions.** Printing an `AdapterInfo` gives one line for a log or beside a picture: `GeForce RTX 5080, Vulkan 1.4.357, driver NVIDIA 621.40`. `driver_version` and `api_version` are the numbers behind it, to compare on one backend.
- **Debug layers.** `DebugMode.Validate` uses the Direct3D 12 debug layer (the Windows "Graphics Tools" optional feature) or the Vulkan validation layers (the Vulkan SDK) when installed, and goes on without them; `DebugMode.Strict` fails with `Missing(feature: Feature.DebugLayer)` when they are absent.
- **Shaders.** Write shaders directly in Mk (`shader compute(X, Y, Z)`, `shader vertex`, `shader fragment` and shared CPU/GPU `gpu` helpers) and compile them with `gpu.ShaderOf(Fn)` — the compiler emits SPIR-V 1.6 natively in Go and compiles HLSL SM 6 to DXIL via `dxc` when present (`--dxc`, `MK_DXC`, `--require-dxil`). Existing HLSL-compiled `ShaderCode` blobs remain fully supported side by side so renderers can migrate one kernel at a time; see [Compiling shaders](#compiling-shaders). Nothing compiles shaders at run time.

## Objects and their lifetimes

`Open` returns a `Device`, which owns the adapter and everything made on it. Each `New*` call returns a linear handle (`Buffer`, `Texture`, `TextureView`, `Sampler`, `Shader`, `BindGroupLayout`, `PipelineLayout`, `BindGroup`, `RenderPipeline`, `ComputePipeline`, `BottomLevel`, `TopLevel`, `Swapchain`) that is ended by its `Close`, which takes the device: `buf.Close(dev)`. The compiler checks that every handle is closed on every path, so a function that makes several registers an `onerr` or `defer` close after each one.

- A handle is a small value (a slot and a generation), so passing it is free. A handle used after its object was closed, or on another device, fails with `Invalid(misuse: Misuse.StaleHandle)`; closing one on another device panics (code 12).
- Closing an object still in use is safe: the native object goes once the GPU and every bind group that holds it are done with it. A bottom level also stays while a top level holds it.
- `Device.Close(io)` waits for the GPU, releases the device and returns its `Leaks`: the native objects still alive (zero when every handle was closed) and the debug layer's errors and warnings. A test asserts `leaks.native == 0 && leaks.errors == 0`. `Device.Abandon(io)` releases it without counting, for error paths: `onerr dev.Abandon(io)`.
- A program that never waits still gets that memory back: `Device.Encoder` releases what the GPU has finished with. `Device.WaitIdle` and `Device.MapRead` do too.
- Memory comes from the driver in blocks that stay until `Device.Close`, so a device holds more than its buffers and textures take. Compare a budget with `reserved` of `Device.Memory`, not with a sum of sizes; the driver adds some memory of its own to it.
- Nothing limits how many submissions are unfinished at once, since `Encoder.Submit` never waits. The device has room for the records of 16; past that, or when the uploads of unfinished submissions fill its upload buffers, it takes more from its heap and in blocks from the driver. A program whose heap must not depend on how fast the GPU is waits before it gets that far ahead; a swapchain's `Acquire` already does, by `frames_in_flight`.
- Every resource starts zeroed: a buffer or texture read before it is written reads zeros on every backend.

## Recording and submitting

`Device.Encoder(label)` starts a command list. Inside it, `Encoder.RenderPass(&desc)` opens a render pass on its colour and depth attachments and `Encoder.ComputePass(label)` a compute pass; each pass is linear and ends with `End`. Between passes the encoder records copies (`CopyBuffer`, `CopyBufferToTexture`, `CopyTextureToBuffer`, `CopyTexture`) and `WriteBuffer`. `Encoder.Submit()` sends the work to the GPU's queue; `Encoder.Abandon()` drops it unsent.

- Recording only stores commands; nothing calls the driver until `Submit`, which replays them in one go. A pass's calls cost a few stores each.
- Synchronisation is the library's: it tracks the state of every buffer and every texture subresource and inserts the barriers each use needs, including between passes and between a copy and a draw. A program never writes a barrier.
- Draw and dispatch state is checked as it is recorded: a draw with no pipeline, a bind group whose layout does not match the pipeline's, a missing vertex or index buffer, or a dynamic offset count that differs from the layout is noted, and `Encoder.Submit` then fails with the first one, `Invalid(misuse, at)` with `at` the index of the offending command, before anything reaches the driver. The encoder is still the caller's, to `Abandon`.
- `Device.WriteBuffer` and `Device.WriteTexture` copy at once through an upload ring and are ordered before the next submit. `Device.ReadTexture` waits for the GPU and copies a region into an arena.
- A buffer the CPU reads or writes directly is a staging buffer: `map_read` with only `copy_dst`, or `map_write` with only `copy_src`. Copy into or out of it on the encoder; `Device.MapRead` waits for the GPU's last use and returns a linear `Mapped` view, ended by `Unmap`.

## Tracing rays

A compute shader can trace rays with inline ray queries (`RayQuery` in HLSL) on a device opened with `features.ray_query`. It traces a scene of two levels. A `BottomLevel` holds triangles in their own space. A `TopLevel` holds instances: each places one bottom level with a 3x4 matrix, and carries the index the shader reads as `CommittedInstanceID` and an 8-bit mask that a ray's own mask must share a bit with.

1. **Size and make them.** A desc gives the largest build a structure must hold. `Device.BottomLevelSizes` and `Device.TopLevelSizes` tell the device memory it takes and the scratch bytes a build and an update need, before anything is allocated.
2. **Build.** `Encoder.BuildBottomLevel` reads f32 positions and u32 indices from buffers with `accel_input` usage, and `Encoder.BuildTopLevel` takes the instances as a slice. Both work in a scratch buffer, whose only usage is `accel_scratch`. Builds may share the same scratch bytes, but then they run one after the other.
3. **Bind and trace.** Give the shader a `BindingKind.TopLevel` entry, bind `Bound.TopLevel(t: &top)`, and dispatch.

When geometry moves, `Encoder.UpdateBottomLevel` follows new positions of the same triangles for less than a build costs, if the structure was made `updatable`. Rays slow down as the shape drifts from the one that was built, so build again now and then. After a bottom level is built or updated, every top level that holds it must be built again: until then a dispatch that traces it is refused with `Misuse.StaleTopLevel`.

- Barriers are the library's here too. A build waits for the compute pass or copy that writes its vertices, and a trace for the builds before it.
- Building a structure that earlier work still traces is safe: the build waits for that work.
- The library checks handles, counts, ranges, alignment and matrices, but it cannot see the contents of a buffer. Positions must be finite and indices must be below `vertex_count`. An index past the end makes the build itself invalid: the GPU reads memory outside the geometry, and the device may be lost. Check indices that come from outside the program before uploading them.
- A hit exactly at `TMin` or `TMax` of a ray may count or not: adapters differ. Leave a margin where it matters, for example when a shadow ray ends on the surface of a light.
- A triangle `a`, `b`, `c` shows its front to a ray when the ray runs against `cross(b - a, c - a)` in the triangle's own space, with the cross product of right-handed axes. An instance that mirrors does not change which side is the front.

A shader that traces needs shader model 6.5: compile it with `-T cs_6_5`.

## Presenting to a window

`Device.NewSwapchain(io, &win, options)` attaches a swapchain to a [`window.Window`](window.md). `SwapchainOptions` chooses the format (`Bgra8UnormSrgb` by default; `Bgra8Unorm` keeps bytes as they are), the `PresentMode` (`Fifo` waits for vertical blank; `Mailbox` and `Immediate` fall back to it where absent) and 2 or 3 buffers. Each frame:

1. `Device.Acquire(io, mut sc)` returns `Acquired.Ready(frame)`, `Acquired.Outdated` (the window changed size: call `Device.Resize` with `window.Size()`, then acquire again) or `Acquired.Hidden` (minimised: wait for a window event).
2. Record passes whose colour attachment is `frame.View()`.
3. `Device.Present(io, frame)` consumes the frame. A frame not presented is ended by `frame.Abandon()`, after which the next `Acquire` reports `Outdated`.

`Device.Acquire` waits while `frames_in_flight` frames are still on the GPU, so the CPU stays at most that many frames ahead. On a `window.EventKind.Resized` event, call `Device.Resize` with the new size before the next acquire.

To end, present or abandon the frame, then close the swapchain, the window and the device in this order: `sc.Close(io, dev)`, which waits for the GPU, `win.Close()`, `dev.Close(io)`. A program that wants the window gone at once closes the window first. It is hidden then, the swapchain can still acquire and present, and the system's window is destroyed by the swapchain's `Close`. The swapchain always goes before its device.

## Sharing a buffer between two devices

A program can paint with one device and show the result with another, each in a task of its own. The window then never waits for a long submission of the painter, and a lost painter does not take the window along. A shared buffer hands the pictures over inside the adapter's memory, without a way through the host.

1. **Make it.** `Device.NewSharedBuffer` on the painting device returns the writing end and a key. The key is an ordinary value: send it to the other task through a `Chan`.
2. **Open it.** `Device.OpenSharedBuffer(&key, label)` on the other device returns the reading end.
3. **Write.** `SharedWriter.Target` names the buffer to fill, `SharedWriter.Buffer(i)` gives it to commands, and `SharedWriter.Publish` waits until the GPU has filled it and then makes it the newest content.
4. **Read.** `SharedReader.Latest` names the newest content, or none before the first. It never waits.

Behind both ends are three buffers that take turns, so a shared buffer takes three times its size. Each end can use only the buffer it holds, and any other is `Invalid(misuse: Misuse.NotHeld)` at `Submit`. All three can be bound at the start: make one bind group for each index and choose by the index that `Target` or `Latest` returned.

- Neither end waits for the other. A slow reader skips contents and goes on with the newest. A slow writer leaves the reader its last content for as long as it takes.
- The bytes of a target are left over from an earlier content. Write every byte that the reader looks at.
- Contents have numbers from 1, so a reader that sees the same number again has nothing new to draw.
- Both devices must be opened with `features.shared_buffers`, on the same adapter and driver. `Missing(Feature.SharedBuffers)` and `Invalid(misuse: Misuse.AdapterMismatch)` say that it cannot be done here. The way through the host then still works: `Device.MapRead` on a staging buffer there, `Device.WriteBuffer` here.
- The ends, the key and the devices close in any order. What was published stays readable after the writer and its device are gone, and the memory goes with the last of them.
- When the reader's device is lost, close the reader and that device, and open the key again on a new one: it finds the newest content. When the writer's device is lost, the reader keeps what it has. The writer cannot be replaced, so make a new shared buffer and send its key. A reset of the adapter can lose both devices, and each reports its own loss.
- `Device.Memory` counts the three buffers once: for the writing device until the writer is closed, then for the reading one.

[Hand pictures to another device](#hand-pictures-to-another-device) shows both tasks.

## Compiling shaders

`std.gpu` supports both **native Mk shaders** compiled directly by `mk` and precompiled external HLSL **`ShaderCode`** blobs side by side. Both share the same device validation, resource lifetimes, automatic barriers and bind-group layouts, so an application can adopt native Mk kernels incrementally without rewriting an existing rendering pipeline.

### Native Mk shaders

Mark shared CPU/GPU helper functions with `gpu`, and shader entry points with `shader compute(X, Y, Z)`, `shader vertex` or `shader fragment`. Obtain a `CompiledShader` at compile time with `gpu.ShaderOf(Fn)` (including const-generic specializations such as `gpu.ShaderOf(Reduce[256])`):

- **Numeric results.** `Round` chooses the integer farther from zero at a tie. `RoundEven` chooses the even integer. The normalized pack functions use `Round`. Compare results with identical inputs. A difference in the last bit of a division before packing can cross a quantization boundary.
- **Texture access.** Use `Load` for floating point textures, `LoadU32` for unsigned and `LoadI32` for signed textures where those methods exist. Storage writes follow the same rule. Filtered samples require floating point components. The compiler reports a mismatched operation as `E1302`.
- **Dual output and caching.** `mk` lowers reachable `ShaderOf` roots to `GPUIR`, verifies workgroup-uniform barrier reachability (`E1305`), emits SPIR-V 1.6 natively in pure Go, and emits HLSL SM 6.0/6.2/6.5 compiled to DXIL via `dxc` (discovered from `--dxc`, `MK_DXC`, bundled tools, Windows SDK or `PATH`). Pass `--require-dxil` to fail with `E1306` if `dxc` is missing, and `--emit-gpu <dir>` to inspect `.spv`, `.spvasm`, `.hlsl`, `.dxil` and `.gpuir` artifacts.
- **Reflected setup and typed buffers.** `CompiledShader` carries embedded SPIR-V/DXIL blobs, reflection metadata (`bindings`, `workgroup_size`, `immediate_size`), and exact inferred `RequiredFeatures()` (`shader_f16`, `storage_16bit`, `float32_inf_nan`, `ray_query`, subgroup operation classes and shader stages) so programs that do not use advanced features never raise their hardware baseline. Use `Device.NewShaderFrom`, `Device.NewBindGroupLayoutFrom`, `Device.NewKernel`, `TypedBuffer[T]` and `ComputePass.DispatchFor` to avoid hand-written binding tables, or pass `compiled.code` into existing `Device.NewShader` calls.
- **CPU/GPU layout guarantees.** `BytesOf(&v)`, `SliceBytes(xs)`, `SliceBytesMut(mut xs)` and `VertexLayoutOf[V](step_mode)` enforce shared CPU/GPU scalar/std140/std430 alignment, zero hidden padding, row-major `Mat3f`/`Mat4f` and valid attribute formats at compile time (`E1302`).
- **Portable math, reductions and raster/compute primitives.** `std.gpu` provides shared CPU/GPU `Vec2f`..`Vec4f`, `Vec*i`, `Vec*u`, `Mat3f`, `Mat4f`, exact IEEE-754 `F16` (including single-rounding `F16.Fma`), `F32ToF16Bits`/`F16BitsToF32`, `PreciseAdd`/`PreciseSub`/`PreciseMul` and bit-exact single-rounding IEEE-754 `PreciseFma` across CPU, Vulkan, Direct3D 12 and WARP, `gpu.NumWorkgroups` on both Vulkan and Direct3D 12 (direct and indirect dispatch), multi-stage portable `WorkgroupReduce*` and `WaveReduce*` (using genuine subgroup/lane identities with multi-stage workgroup fallback for arbitrary wave widths, partial waves and non-power-of-two workgroups), storage textures (`StorageTex2D*`, `StorageTex3D*`), 3D textures (`Texture3D`), `DepthTexture2DArray`, multi-target fragment outputs (`FragOut2`..`FragOut4`, `FragDepth`), storage/workgroup atomics (`Min`/`Max`), indirect draw/dispatch (`DrawIndirect`, `DrawIndexedIndirect`, `DispatchIndirect`), and inline hardware ray queries (`RayQuery` with `TraceNearest`, `TraceAny`, candidate inspection, barycentrics, front-face and 3x4 instance transforms on both Direct3D 12 DXR Tier 1.1 and Vulkan).
- **Compile-time specialization & thread-private state.** Wrap struct fields or shader bindings in `gpu.When[const Enabled: bool, T]` to omit disabled fields (0 bytes on both CPU and GPU) and disabled bindings (removed from reflection, `RequiredFeatures()` and shader interfaces) without a preprocessor. Declare invocation-private mutable GPU state with `gpu var Name: T = Init` (lowered to SPIR-V `StorageClass.Private` and HLSL file-scope `static`, rejected from host CPU code with `E1301`).
- **Scalable SPIR-V validation & scope.** `Device.NewShader` (`ReflectSpirv`) and `CheckShaderWith(a, ...)` dynamically scale up to `32,768` types, `32,768` integer constants, `131,072` tracked decorations (`O(D log D)` sorting) and `4,096` globals while `CheckShader` stays zero-allocation for small shaders. Dedicated ray-tracing pipeline stages remain future work; inline `RayQuery` runs in compute shaders on both Direct3D 12 (DXR Tier 1.1) and Vulkan.

### External HLSL shaders

External shaders are written in HLSL and compiled ahead of time with [DXC](https://github.com/microsoft/DirectXShaderCompiler) into two blobs: SPIR-V for Vulkan and DXIL for Direct3D 12. A program embeds both, usually with `build.File`, and passes them as one `ShaderCode`. Use one DXC release for every blob and pin it; the dogfoods use v1.9.2609.

For each entry point, with `<s>` the stage (`vs`, `ps` or `cs`):

```sh
dxc -T <s>_6_0 -E <entry> -O3 -Zpr -Qstrip_debug -Fo shader.dxil shader.hlsl
dxc -T <s>_6_0 -E <entry> -O3 -Zpr -spirv -fspv-target-env=vulkan1.3 -fvk-use-dx-layout -fvk-support-nonzero-base-vertex -fvk-support-nonzero-base-instance -Fo shader.spv shader.hlsl
```

Add `-fvk-use-dx-position-w` for a pixel shader's SPIR-V. With these flags both backends see the same matrices, buffer layouts, clip space and vertex and instance ids. Each stage is its own `Shader`, so a file holding a vertex and a pixel shader is compiled twice, once per entry.

The binding convention, which `CheckShader` enforces:

| HLSL | Means |
|---|---|
| `register(xN, spaceG)` | Binding N of bind group G, whatever the register class `x` (`b`, `t`, `u`, `s`); N is unique within a group across classes |
| `[[vk::push_constant]] ConstantBuffer<T> pc : register(b0, space8);` | The immediates: the bytes `SetImmediates` writes, at most the pipeline layout's `immediates` size |
| `[[vk::location(n)]] float3 pos : LOC<n>` | Vertex attribute at location n |
| Matrices | Row-major (`-Zpr`) on both backends |

`CheckShader(code, stage, entry)` reads both blobs without a device and checks that the SPIR-V holds the entry point for that stage, follows the convention and stays within the reader's bounds, and that the DXIL container is signed and of that stage; it is cheap enough to run in a test on every target. `Device.NewShader` runs the same checks, and `NewRenderPipeline` and `NewComputePipeline` check the shaders' bindings against the pipeline layout.

A shader reaches memory only through its bindings, because that is where the library checks sizes, lifetimes and barriers. SPIR-V that turns a number into a pointer, an image or an acceleration structure (`vk::RawBufferLoad` in HLSL, for example), or that has a resource without a set or a binding, is refused as `BadShader`.

### Infinities and NaN in shaders

A Vulkan driver may compile a shader as if no result were ever infinite, NaN or a negative zero, unless the shader forbids it. The arithmetic can still produce them, and then a test for them says what it likes: common drivers call infinities finite in `x - x == 0`, for example. No form of the test is guaranteed, `isfinite` included. A kernel that relies on one declares the SPIR-V execution mode `SignedZeroInfNanPreserve` for 32 bits:

```hlsl
#ifdef __spirv__
[[vk::ext_capability(4466)]] // SignedZeroInfNanPreserve
[[vk::ext_extension("SPV_KHR_float_controls")]]
#endif
[numthreads(64, 1, 1)]
void CsMain(uint3 id : SV_DispatchThreadID) {
#ifdef __spirv__
    vk::ext_execution_mode(4461, 32); // SignedZeroInfNanPreserve
#endif
```

`AdapterInfo.features.float32_inf_nan` tells whether the adapter keeps that promise (`shaderSignedZeroInfNanPreserveFloat32`). Ask for the feature in `DeviceOptions`: without it `Device.NewShader` refuses such a kernel with `Missing(feature: Feature.Float32InfNan)`. Direct3D 12 has nothing to ask, so it reports the feature as missing, and the DXIL carries no such declaration. The declaration covers 32-bit floats only, and says nothing about rounding or denormals.

The dogfoods [scene](../../Dogfoods/scene) and [sketch](../../Dogfoods/sketch) each keep their HLSL in `shaders/`, the blobs in `shaders/bin`, and a `tools/shaders.ps1` that runs both command lines, runs `CheckShader` on every pair, and writes a module that embeds the blobs with the SHA-256 of each source and blob, so a test checks the committed blobs match their sources without DXC.

## The renderer pattern: pass fields, not self

A renderer usually keeps the device and everything made on it in one linear struct, built by a function that closes what it has made when a later step fails, and ended by a `Close` that releases it all in reverse order and returns the device's `Leaks`. Recording borrows the device mutably (the encoder holds it) while the passes borrow pipelines, bind groups and views. A method on `&mut self` cannot hand out both, so give the recording function the fields it needs, one by one:

```mk
// verdict: ok
import std.gpu

struct Renderer {
    dev: gpu.Device
    pipe: gpu.RenderPipeline
    group: gpu.BindGroup
}

// Record draws one triangle into target; it borrows pipe and group while the
// caller's encoder borrows the device.
Record(
    enc: mut gpu.Encoder,
    target: &gpu.TextureView,
    pipe: &gpu.RenderPipeline,
    group: &gpu.BindGroup,
) {
    colors := [gpu.ColorAttachment(
        target: target,
        resolve: none,
        load: gpu.Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
        store: gpu.Store.Store,
    )]
    desc := gpu.PassDesc(colors: colors[..], depth: none, label: "triangle")
    var pass := enc.RenderPass(&desc)
    pass.SetPipeline(pipe)
    var no_offsets: [0]u32 = []
    pass.SetBindGroup(0, group, no_offsets[..])
    pass.Draw(3, 1, 0, 0)
    pass.End()
}

Renderer.Frame(mut self, target: &gpu.TextureView): gpu.Error!void {
    var enc := try self.dev.Encoder("frame")
    onerr enc.Abandon()
    Record(mut enc, target, &self.pipe, &self.group)
    try enc.Submit()
}
```

The `Dogfoods/scene` renderer is this pattern at full size: about sixty objects, created under `onerr` closes and released by one `Close`.

## Debugging

- `DebugMode.Off` (the default) runs the portable checks only. `Validate` adds the driver's debug layer where installed and turns its errors into the device's sticky error, so the next call fails. `Strict` requires the layer and also fails on its warnings, except those about performance.
- `Device.TakeMessages(a)` returns the layer's messages since the last call, with their `Severity`, id and text.
- `Device.LoseAt(point)` is for tests of code that recovers from a lost device. It loses the device in the next allocation, submission or wait (`LossPoint`), and from then on every call fails with `DeviceLost`, as after a real loss. A device opened with `DebugMode.Off` refuses it with `Invalid(misuse: Misuse.BadUsage)`, so a release build that leaves the call in does not lose its device.
- `Encoder.PushDebugGroup(label)` and `PopDebugGroup`, and the same on passes, name regions of a frame for a GPU debugger such as PIX or RenderDoc; every `label` argument names its object there too.
- `Device.Close`'s `Leaks` counts what was not released, and the debug layer's errors and warnings over the device's life.

## Errors

| Error | When |
|---|---|
| `Unsupported` | No GPU backend on this target |
| `NoAdapter` | No adapter matches `DeviceOptions` (backend, software, adapter id) |
| `Missing(feature)` | `DeviceOptions.features` asked for one the adapter lacks, or `Strict` without a debug layer |
| `Invalid(misuse, at)` | The program broke a rule; `misuse` says which (`Misuse` formats as a sentence) and `at` the command, entry or attribute index, or -1 |
| `DeviceLost(reason)` | The driver reset or removed the device, or reports work as finished that it never got; it is unusable, so close it and open another |
| `OutOfDeviceMemory` | GPU memory is exhausted; `OutOfMemory` is the CPU side's |
| `SurfaceLost` | The swapchain's window is gone |
| `Driver(code, call)` | A driver call failed in a way none of the above covers; `call` names it |
| `Canceled` | The task was canceled while waiting for the GPU |

`DeviceLost` and the debug layer's errors are sticky: after one, every call on the device fails the same way until it is closed. Other errors leave the device as it was.

## Examples

### A native Mk compute kernel

Shares a `gpu` helper between CPU and GPU, compiles a const-generic compute shader with `gpu.ShaderOf`, uses `TypedBuffer` and `Kernel` with reflected bind-group layouts, and closes every resource before closing the device:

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

### Native Mk vertex and fragment shaders

Declares a vertex layout with `gpu.Attr[Loc, T]`, derives the pipeline's `VertexLayout` with `gpu.VertexLayoutOf`, compiles `shader vertex` and `shader fragment` entry points with `gpu.ShaderOf`, and uses `gpu.Mat4f` push immediates:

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
    vs_compiled := gpu.ShaderOf(TriVs)
    fs_compiled := gpu.ShaderOf(TriFs)
    vs := try dev.NewShaderFrom(&vs_compiled, "tri_vs")
    defer vs.Close(dev)
    fs := try dev.NewShaderFrom(&fs_compiled, "tri_fs")
    defer fs.Close(dev)

    var no_groups: [0]&gpu.BindGroupLayout = []
    layout := try dev.NewPipelineLayout(no_groups[..], int(vs_compiled.immediate_size), "tri_pl")
    defer layout.Close(dev)

    vbufs := [gpu.VertexLayoutOf[VertexIn](gpu.StepMode.Vertex)]
    targets := [gpu.ColorOf(gpu.TextureFormat.Rgba8Unorm)]
    var pd := gpu.DefaultRenderPipeline
    pd.vertex_layouts = vbufs[..]
    pd.targets = targets[..]
    return try dev.NewRenderPipeline(io, &layout, &vs, some(&fs), pd)
}
```

### Native Mk inline hardware ray query

Traces rays inside a compute shader against a `gpu.AccelStruct` (`Features.ray_query` on Direct3D 12 DXR Tier 1.1 and Vulkan). `CompiledShader.RequiredFeatures()` automatically sets `ray_query = true`:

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

NeedsRayQuery(): bool {
    cs := gpu.ShaderOf(TraceShadowCs)
    return cs.RequiredFeatures().ray_query
}
```

The remaining examples take their shaders as external `ShaderCode` arguments; a program embeds the blobs with `build.File`.

### Render offscreen and read back

Draws one triangle into a texture and reads its pixels back, tight RGBA8 rows, without a window, as a test does:

```mk
// verdict: ok
import std.gpu

const Size: int = 64

Triangle(
    a: &Arena,
    io: Io,
    dev: mut gpu.Device,
    vs_code: gpu.ShaderCode,
    ps_code: gpu.ShaderCode,
): gpu.Error![]u8 from a {
    var td := gpu.DefaultTextureDesc
    td.width = Size
    td.height = Size
    td.format = gpu.TextureFormat.Rgba8Unorm
    td.usage.render_target = true
    td.usage.copy_src = true
    tex := try dev.NewTexture(td)
    defer tex.Close(dev)
    target := try dev.NewView(&tex, gpu.DefaultViewDesc)
    defer target.Close(dev)

    var no_groups: [0]&gpu.BindGroupLayout = []
    layout := try dev.NewPipelineLayout(no_groups[..], 0, "triangle")
    defer layout.Close(dev)
    vs := try dev.NewShader(vs_code, gpu.Stage.Vertex, "VsMain", "triangle vs")
    defer vs.Close(dev)
    ps := try dev.NewShader(ps_code, gpu.Stage.Fragment, "PsMain", "triangle ps")
    defer ps.Close(dev)
    targets := [gpu.ColorOf(gpu.TextureFormat.Rgba8Unorm)]
    var pd := gpu.DefaultRenderPipeline
    pd.targets = targets[..]
    pipe := try dev.NewRenderPipeline(io, &layout, &vs, some(&ps), pd)
    defer pipe.Close(dev)

    var enc := try dev.Encoder("offscreen")
    onerr enc.Abandon()
    colors := [gpu.ColorAttachment(
        target: &target,
        resolve: none,
        load: gpu.Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
        store: gpu.Store.Store,
    )]
    desc := gpu.PassDesc(colors: colors[..], depth: none, label: "triangle")
    var pass := enc.RenderPass(&desc)
    pass.SetPipeline(&pipe)
    pass.Draw(3, 1, 0, 0)
    pass.End()
    try enc.Submit()
    region := gpu.TextureRegion(texture: &tex, mip: 0, layer: 0, x: 0, y: 0, aspect: gpu.Aspect.All)
    return try dev.ReadTexture(a, io, region, gpu.Extent(width: Size, height: Size, layers: 1))
}

// Run opens WARP, so it runs on any Windows machine, GPU or not.
Run(sys: &System, vs: gpu.ShaderCode, ps: gpu.ShaderCode): gpu.Error!int {
    var o := gpu.DefaultDeviceOptions
    o.backend = gpu.Backend.D3d12
    o.software = true
    var dev := try gpu.Open(sys.heap, sys.io, o)
    onerr dev.Abandon(sys.io)
    pixels := try Triangle(sys.arena, sys.io, mut dev, vs, ps)
    leaks := dev.Close(sys.io)
    Assert(leaks.native == 0)
    return pixels.Len()
}
```

### A compute pass

Doubles the floats in a storage buffer and reads them back through a staging buffer. The shader is `RWStructuredBuffer<float> data : register(u0, space0);` with `[numthreads(64, 1, 1)]`:

```mk
// verdict: ok
import std.gpu

Double(
    a: &Arena,
    io: Io,
    dev: mut gpu.Device,
    cs_code: gpu.ShaderCode,
    input: []u8,
): gpu.Error![]u8 from a {
    var bu := gpu.NoBufferUsage
    bu.storage = true
    bu.copy_src = true
    bu.copy_dst = true
    buf := try dev.NewBuffer(input.Len(), bu, "data")
    defer buf.Close(dev)
    try dev.WriteBuffer(&buf, 0, input)
    var ru := gpu.NoBufferUsage
    ru.map_read = true
    ru.copy_dst = true
    rb := try dev.NewBuffer(input.Len(), ru, "readback")
    defer rb.Close(dev)

    vis := gpu.Visibility(vertex: false, fragment: false, compute: true)
    entries := [gpu.LayoutEntry(
        binding: 0,
        visibility: vis,
        kind: gpu.BindingKind.Storage(read_only: false, min_size: 4, stride: 4),
    )]
    bgl := try dev.NewBindGroupLayout(entries[..], "data")
    defer bgl.Close(dev)
    groups := [&bgl]
    layout := try dev.NewPipelineLayout(groups[..], 0, "double")
    defer layout.Close(dev)
    binds := [gpu.BindEntry(
        binding: 0,
        bound: gpu.Bound.Buffer(b: &buf, offset: 0, size: input.Len()),
    )]
    group := try dev.NewBindGroup(&bgl, binds[..], "data")
    defer group.Close(dev)
    cs := try dev.NewShader(cs_code, gpu.Stage.Compute, "CsMain", "double")
    defer cs.Close(dev)
    pipe := try dev.NewComputePipeline(io, &layout, &cs, "double")
    defer pipe.Close(dev)

    var enc := try dev.Encoder("double")
    onerr enc.Abandon()
    var pass := enc.ComputePass("double")
    pass.SetPipeline(&pipe)
    var no_offsets: [0]u32 = []
    pass.SetBindGroup(0, &group, no_offsets[..])
    pass.Dispatch((input.Len() / 4 + 63) / 64, 1, 1)
    pass.End()
    enc.CopyBuffer(&buf, 0, &rb, 0, input.Len())
    try enc.Submit()

    m := try dev.MapRead(io, &rb, 0, input.Len())
    defer m.Unmap()
    out := a.Slice[u8](input.Len()) else { fail OutOfMemory }
    out.CopyFrom(m.Bytes())
    return out[..]
}
```

### Build a scene for rays

Builds one mesh and a scene with two instances of it, and brings both up to date after the vertices moved. The shader declares `RaytracingAccelerationStructure scene : register(t0, space0);`, and its bind group holds `Bound.TopLevel(t: &scene.top)` at binding 0:

```mk
// verdict: ok
import std.gpu

linear struct Scene {
    bottom: gpu.BottomLevel
    top: gpu.TopLevel
    scratch: gpu.Buffer
}

// NewScene makes room for mesh. The device was opened with ray queries.
NewScene(dev: mut gpu.Device, mesh: gpu.TriangleCounts): gpu.Error!Scene {
    geometries := [mesh]
    var bd := gpu.DefaultBottomLevelDesc
    bd.geometries = geometries[..]
    bd.updatable = true
    var td := gpu.DefaultTopLevelDesc
    td.max_instances = 2
    for_bottom := try dev.BottomLevelSizes(bd)
    for_top := try dev.TopLevelSizes(td)
    bottom := try dev.NewBottomLevel(bd)
    onerr bottom.Close(dev)
    top := try dev.NewTopLevel(td)
    onerr top.Close(dev)
    // One buffer serves the builds and the updates, so it fits the largest.
    var size := for_top.build_scratch
    for need in [for_bottom.build_scratch, for_bottom.update_scratch] {
        if need > size {
            size = need
        }
    }
    var su := gpu.NoBufferUsage
    su.accel_scratch = true
    scratch := try dev.NewBuffer(size, su, "scratch")
    return Scene(bottom, top, scratch)
}

// Refresh records the builds for mesh: the first time in full, later as an
// update to the positions its buffer holds by then.
Refresh(
    enc: mut gpu.Encoder,
    scene: &Scene,
    mesh: gpu.TriangleGeometry,
    first: bool,
): gpu.Error!void {
    geometries := [mesh]
    if first {
        try enc.BuildBottomLevel(&scene.bottom, geometries[..], &scene.scratch, 0)
    } else {
        try enc.UpdateBottomLevel(&scene.bottom, geometries[..], &scene.scratch, 0)
    }
    here := gpu.Instance(
        transform: [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0],
        index: 0,
        mask: 0xFF,
        bottom: &scene.bottom,
    )
    // The fourth column moves the second instance 5 along x.
    var there := here
    there.transform[3] = 5.0
    there.index = 1
    placed := [here, there]
    try enc.BuildTopLevel(&scene.top, placed[..], &scene.scratch, 0)
}

Scene.Close(self, dev: mut gpu.Device) {
    Scene(bottom, top, scratch) := self
    top.Close(dev)
    bottom.Close(dev)
    scratch.Close(dev)
}
```

### Hand pictures to another device

`Paint` runs in one task and `Show` in another, and `keys` is a channel between them. Both devices are opened with `features.shared_buffers` on the same adapter:

```mk
// verdict: ok
import std.gpu

const PictureBytes: int = 1920 * 1080 * 16

// Paint hands over count pictures that picture holds one after another.
Paint(
    io: Io,
    dev: mut gpu.Device,
    picture: &gpu.Buffer,
    keys: &Chan[gpu.SharedKey],
    count: int,
): gpu.Error!void {
    var usage := gpu.NoBufferUsage
    usage.storage = true
    usage.copy_dst = true
    (writer: w, key) := try dev.NewSharedBuffer(PictureBytes, usage, "pictures")
    var writer := w
    defer writer.Close(dev)
    keys.Send(io, key) else {
        key.Close()
        return
    }
    for _ in 0..count {
        target := try writer.Target(dev)
        var enc := try dev.Encoder("picture")
        onerr enc.Abandon()
        // A compute pass could paint into writer.Buffer(target) instead.
        enc.CopyBuffer(picture, 0, writer.Buffer(target), 0, PictureBytes)
        try enc.Submit()
        _ = try writer.Publish(io, dev)
    }
}

// Show returns the number of the last picture it drew.
Show(
    io: Io,
    dev: mut gpu.Device,
    keys: &Chan[gpu.SharedKey],
    frames: int,
): gpu.Error!u64 {
    key := keys.Recv(io) else return 0
    defer key.Close()
    var reader := try dev.OpenSharedBuffer(&key, "pictures")
    defer reader.Close(dev)
    var shown: u64 = 0
    for _ in 0..frames {
        picture := (try reader.Latest(dev)) else continue
        if picture.number == shown {
            continue
        }
        // Draw with reader.Buffer(picture.index) here.
        shown = picture.number
    }
    return shown
}
```

### A window's frame loop

Clears a window every frame until it is closed, resizing the swapchain when the window changes and waiting while it is minimised:

```mk
// verdict: ok
import std.gpu
import std.window

Clear(io: Io, dev: mut gpu.Device, sc: mut gpu.Swapchain, win: &window.Window): gpu.Error!bool {
    match try dev.Acquire(io, sc) {
        .Ready(frame) {
            onerr frame.Abandon()
            var enc := try dev.Encoder("frame")
            onerr enc.Abandon()
            colors := [gpu.ColorAttachment(
                target: frame.View(),
                resolve: none,
                load: gpu.Load.Clear(r: 0.1, g: 0.2, b: 0.3, a: 1.0),
                store: gpu.Store.Store,
            )]
            desc := gpu.PassDesc(colors: colors[..], depth: none, label: "clear")
            var pass := enc.RenderPass(&desc)
            pass.End()
            try enc.Submit()
            _ = try dev.Present(io, frame)
            return true
        }
        .Outdated {
            (width: w, height: h) := win.Size()
            try dev.Resize(io, sc, w, h)
            return true
        }
        .Hidden { return false }
    }
}

Run(sys: &System, dev: mut gpu.Device, win: mut window.Window): gpu.Error!void {
    var sc := try dev.NewSwapchain(sys.io, &*win, gpu.DefaultSwapchainOptions)
    defer sc.Close(sys.io, dev)
    for !win.CloseRequested() {
        for ev := win.Poll() {
            match ev.kind {
                .Resized(width, height) { try dev.Resize(sys.io, mut sc, width, height) }
                _ {}
            }
        }
        if !try Clear(sys.io, dev, mut sc, &*win) {
            win.Wait(sys.io) else { return }
        }
    }
}
```

### Refused at compile time

A handle that is never closed does not compile:

```mk
// verdict: reject E0402
import std.gpu

Leak(dev: mut gpu.Device): gpu.Error!void {
    var u := gpu.NoBufferUsage
    u.copy_dst = true
    buf := try dev.NewBuffer(256, u, "leaked") // <- E0402
    zeros: [4]u8 = [0; 4]
    try dev.WriteBuffer(&buf, 0, zeros[..])
}
```

Types with implicit padding cannot cross `gpu.BytesOf`, and duplicate `(group, binding)` slots in a native shader are rejected before any GPU code is emitted:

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

```mk
// verdict: reject E1303
import std.gpu

shader compute(64, 1, 1) DupSlot(
    gid: gpu.GlobalId,
    a: gpu.Storage[0, 0, u32],
    b: gpu.StorageMut[0, 0, u32], // <- E1303
) {
    b[gid.xyz.x] = a[gid.xyz.x]
}
```

## API

<!-- api:begin -->
Stability: Experimental (its API may change before stabilisation).

### `Abs`

```
export gpu Abs(x: f32): f32
```

### `AbsI32`

```
export gpu AbsI32(x: i32): i32
```

### `AccelSizes`

```
export struct AccelSizes
```

The bytes an acceleration structure takes, each a multiple of 256.

Fields:

- `result: int`: Device memory the structure holds while it lives.
- `build_scratch: int`: Scratch memory a build reads and writes.
- `update_scratch: int`: Scratch memory an update reads and writes; 0 when not updatable.

### `AccelStruct`

```
export struct AccelStruct[const G: int, const B: int]
```

Top-level acceleration structure bound at `(group G, binding B)`.
Compute-only; requires `Features.ray_query`.

### `AccelStruct.TraceAny`

```
export gpu AccelStruct[G, B].TraceAny(self, ray: RayDesc, mask: u32, flags: u32): bool
```

Traces an opaque ray with TerminateOnFirstHit and returns true if any
triangle lies within `[ray.t_min, ray.t_max]`.

### `AccelStruct.TraceNearest`

```
export gpu AccelStruct[G, B].TraceNearest(self, ray: RayDesc, mask: u32, flags: u32): RayHit
```

Traces an opaque ray and returns the nearest committed triangle hit.

### `Acos`

```
export gpu Acos(x: f32): f32
```

### `Acquired`

```
export enum Acquired
```

The outcome of Acquire.

Variants:

- `Ready(frame: SurfaceTexture)`
- `Outdated`: The surface changed, or an image was abandoned: Resize, then Acquire.
- `Hidden`: The window is minimised: wait for an event, then Acquire.

### `AdapterId`

```
export struct AdapterId
```

Names one adapter across runs while it is present: its backend and its
LUID (DXGI's AdapterLuid, Vulkan's deviceLUID).

Fields:

- `backend: Backend`
- `luid: u64`

### `AdapterInfo`

```
export struct AdapterInfo
```

One adapter Adapters found. Its Format line, for logs, names the adapter,
the backend with its version, and the driver:
"GeForce RTX 5080, Vulkan 1.4.325, driver NVIDIA 591.44".

Fields:

- `id: AdapterId`
- `name: str`
- `vendor: u32`
- `device: u32`
- `kind: AdapterKind`
- `limits: DeviceLimits`
- `features: Features`
- `driver_version: u64`: The driver's number as the backend gives it: Vulkan's driverVersion,
  which every vendor packs in its own way, or the four 16-bit parts of
  the D3D12 driver's version. Equal numbers of one backend and vendor
  are the same driver; 0 when the driver tells none.
- `api_version: u32`: Vulkan's apiVersion, or the highest D3D12 feature level, 0xc100 for
  12_1.

### `AdapterKind`

```
export open enum AdapterKind
```

What kind of processor an adapter is.

Variants:

- `Discrete`
- `Integrated`
- `Software`: WARP on D3D12; a CPU device on Vulkan.
- `Other`

### `Adapters`

```
export Adapters(a: &Arena, io: Io, backend: Backend): Error!List[AdapterInfo] from a
```

- Flows: The result borrows from a.
- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Lists the adapters of backend (Auto: every backend present), best first.
An adapter missing a requirement or a guaranteed format capability is
not listed. Errors: Unsupported off Windows; Canceled while queued.
O(adapters × formats) driver queries on the blocking pool; allocates
the list and the names in a.

### `Address`

```
export open enum Address
```

What a sampler reads outside 0..1.

Variants:

- `Repeat`
- `MirrorRepeat`
- `ClampToEdge`

### `Asin`

```
export gpu Asin(x: f32): f32
```

### `Aspect`

```
export open enum Aspect
```

The part of a depth-stencil format a view or copy covers.

Variants:

- `All`
- `Depth`
- `Stencil`

### `Atan`

```
export gpu Atan(x: f32): f32
```

### `Atan2`

```
export gpu Atan2(y: f32, x: f32): f32
```

### `Attr`

```
export struct Attr[const Loc: int, T]
```

Fields:

- `val: T`

### `Backend`

```
export open enum Backend
```

Which graphics API a device runs on.

Variants:

- `Auto`: D3D12 first on Windows, then Vulkan; Vulkan elsewhere.
- `D3d12`
- `Vulkan`

### `BindEntry`

```
export struct BindEntry
```

One entry of a bind group.

Fields:

- `binding: int`
- `bound: Bound`

### `BindGroup`

```
export linear struct BindGroup
```

Resources bound together; each lives while the group does.

### `BindGroup.Close`

```
export BindGroup.Close(self, dev: mut Device)
```

Gives the group back. O(1).

### `BindGroupLayout`

```
export linear struct BindGroupLayout
```

The shape of a bind group.

### `BindGroupLayout.Close`

```
export BindGroupLayout.Close(self, dev: mut Device)
```

Gives the layout back. O(1).

### `BindingKind`

```
export open enum BindingKind
```

What one binding of a group holds.

Variants:

- `Uniform(dynamic: bool, min_size: int)`: A constant buffer. dynamic: its offset is given at SetBindGroup, and
  the buffer needs uniform_dynamic. min_size bounds the shader's block.
- `Storage(read_only: bool, min_size: int, stride: int)`: stride: 0 for ByteAddressBuffer, sizeof(T) for StructuredBuffer<T>.
  A writable one is visible to compute only.
- `Texture(sample: SampleType, dimension: ViewDimension, multisampled: bool)`
- `Sampler(comparison: bool)`
- `TopLevel`: A top level acceleration structure for ray queries, visible to compute
  only. HLSL: RaytracingAccelerationStructure. Needs Features.ray_query.
- `StorageTexture(format: TextureFormat, dimension: ViewDimension, read_only: bool)`: A storage texture for direct image loads/stores. A writable one is
  visible to compute only; Cube and CubeArray are not allowed.

### `BitsToF16`

```
export gpu BitsToF16(b: u16): F16
```

### `BitsToF32`

```
export gpu BitsToF32(b: u32): f32
```

### `BitsToI32`

```
export gpu BitsToI32(b: u32): i32
```

### `Blend`

```
export struct Blend
```

Colour and alpha blend equations.

Fields:

- `color: BlendComponent`
- `alpha: BlendComponent`

### `BlendComponent`

```
export struct BlendComponent
```

One blend equation.

Fields:

- `src: BlendFactor`
- `dst: BlendFactor`
- `op: BlendOp`

### `BlendFactor`

```
export open enum BlendFactor
```

A blend factor.

Variants:

- `Zero`
- `One`
- `Src`
- `OneMinusSrc`
- `SrcAlpha`
- `OneMinusSrcAlpha`
- `Dst`
- `OneMinusDst`
- `DstAlpha`
- `OneMinusDstAlpha`
- `Constant`
- `OneMinusConstant`

### `BlendOp`

```
export open enum BlendOp
```

A blend operation.

Variants:

- `Add`
- `Subtract`
- `ReverseSubtract`
- `Min`
- `Max`

### `BlendOver`

```
export const BlendOver: Blend = Blend(
    color: BlendComponent(src: BlendFactor.One, dst: BlendFactor.OneMinusSrcAlpha, op: BlendOp.Add),
    alpha: BlendComponent(src: BlendFactor.One, dst: BlendFactor.OneMinusSrcAlpha, op: BlendOp.Add),
)
```

Premultiplied-alpha "over".

### `BottomLevel`

```
export linear struct BottomLevel
```

Triangles in their own space, ready for instances to place. Linear: end it
with Close.

### `BottomLevel.Close`

```
export BottomLevel.Close(self, dev: mut Device)
```

Gives the bottom level back; its memory goes when the GPU and every top
level built with it are done with it. Panics (code 12) given another
device. O(1).

### `BottomLevelDesc`

```
export struct BottomLevelDesc
```

The largest build a bottom level must hold. Start from
DefaultBottomLevelDesc and set geometries.

Fields:

- `geometries: []TriangleCounts`: One entry per geometry, 1 to 65,536 of them. A build may use fewer
  geometries, and fewer vertices and indices in each.
- `prefer: BuildPreference`
- `updatable: bool`: Allows UpdateBottomLevel, at some cost in memory and ray speed.
- `label: str`

### `Bound`

```
export enum Bound
```

The resource a bind entry points at.

Variants:

- `Buffer(b: &Buffer, offset: int, size: int)`
- `View(v: &TextureView)`
- `Sampler(s: &Sampler)`
- `TopLevel(t: &TopLevel)`

### `Buffer`

```
export linear struct Buffer
```

A GPU buffer its device owns. Linear: end it with Close.

### `Buffer.Close`

```
export Buffer.Close(self, dev: mut Device)
```

Gives the buffer back; the native buffer goes when the GPU and every
bind group are done with it. Panics (code 12) given another device. O(1).

### `BufferUsage`

```
export struct BufferUsage
```

What a buffer may be used for. Start from NoBufferUsage and set fields.

Fields:

- `vertex: bool`
- `index: bool`
- `uniform: bool`: Bound to a non-dynamic Uniform entry.
- `uniform_dynamic: bool`: Bound to a dynamic Uniform entry. The D3D12 resource is 64 KiB larger
  than asked (zeroed, never addressable through the API).
- `storage: bool`
- `indirect: bool`: Read as draw or dispatch arguments by DrawIndirect, DrawIndexedIndirect,
  or DispatchIndirect.
- `copy_src: bool`
- `copy_dst: bool`
- `map_read: bool`: Readable by MapRead; only with copy_dst.
- `map_write: bool`: Writable by MapWrite; only with copy_src.
- `accel_input: bool`: Vertices and indices of bottom level builds; needs Features.ray_query.
  Not with map_read or map_write.
- `accel_scratch: bool`: Scratch memory of acceleration structure builds; needs
  Features.ray_query. Alone: with no other usage. Never zeroed, and its
  bytes have no meaning after a build.

### `BuildPreference`

```
export open enum BuildPreference
```

What a build optimises for.

Variants:

- `FastTrace`: Faster rays, slower builds: geometry built once and traced often.
- `FastBuild`: Faster builds, slower rays: geometry rebuilt almost every frame.

### `BytesOf`

```
export BytesOf[T: Plain](v: &T): []u8 from v
```

- Flows: The result borrows from v.

Reinterprets a plain, zero-padded value as a read-only byte slice for GPU
upload. Checked at compile time: types with implicit padding are E1302.

### `Call`

```
export open enum Call
```

The driver call a Driver error came from.

Variants:

- `CreateFactory`
- `EnumAdapters`
- `CreateDevice`
- `CreateHeap`
- `CreateResource`
- `CreateRootSignature`
- `CreatePipeline`
- `CreateSwapchain`
- `ResizeBuffers`
- `Present`
- `ExecuteCommandLists`
- `Signal`
- `CreateInstance`
- `EnumeratePhysicalDevices`
- `AllocateMemory`
- `CreateImage`
- `CreateBuffer`
- `CreateDescriptorPool`
- `CreateSemaphore`
- `AcquireNextImage`
- `QueueSubmit`
- `QueuePresent`
- `WaitSemaphores`
- `Map`

### `Ceil`

```
export gpu Ceil(x: f32): f32
```

### `CheckShader`

```
export CheckShader(code: ShaderCode, stage: Stage, entry: str): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Checks code's SPIR-V by the module-level rules (bounded full walk, the
binding convention, no counters or combined samplers, no memory reached
but through a binding, the immediates layout) with no device: what
tools/gpushaders runs at build time.
Uses fixed stack tables (up to 1,024 types, 512 integer constants, 2,048
tracked decorations, and 128 globals); for larger shaders use
CheckShaderWith.
Errors: Invalid(MissingSpirv), Invalid(BadShader), Invalid(ShaderMismatch),
Invalid(StageMismatch), Invalid(LimitExceeded), Invalid(UnsignedDxil).
O(words + decs log decs); allocates nothing.

### `CheckShaderWith`

```
export CheckShaderWith(a: &Arena, code: ShaderCode, stage: Stage, entry: str): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Checks code's SPIR-V by the module-level rules using a temporary sub-arena
of a for dynamically grown parser tables (up to 32,768 types, 32,768 integer
constants, 131,072 tracked decorations, and 4,096 globals), and checks DXIL
when present.
Errors: Invalid(MissingSpirv), Invalid(BadShader), Invalid(ShaderMismatch),
Invalid(StageMismatch), Invalid(LimitExceeded), Invalid(UnsignedDxil),
OutOfMemory.
O(words + decs log decs); frees all temporary scratch before returning.

### `Clamp`

```
export gpu Clamp(x: f32, lo: f32, hi: f32): f32
```

### `ClampI32`

```
export gpu ClampI32(x: i32, lo: i32, hi: i32): i32
```

### `ClampU32`

```
export gpu ClampU32(x: u32, lo: u32, hi: u32): u32
```

### `ClipPos`

```
export struct ClipPos
```

Fields:

- `xyzw: Vec4f`

### `ColorAttachment`

```
export struct ColorAttachment
```

One colour attachment of a pass.

Fields:

- `target: &TextureView`
- `resolve: ?&TextureView`
- `load: Load`
- `store: Store`

### `ColorOf`

```
export ColorOf(format: TextureFormat): ColorTarget
```

A target of format with no blending, writing every channel. O(1).

### `ColorTarget`

```
export struct ColorTarget
```

One colour target of a pipeline.

Fields:

- `format: TextureFormat`
- `blend: ?Blend`
- `write: ColorWrites`

### `ColorWrites`

```
export struct ColorWrites
```

Channels a target writes.

Fields:

- `r: bool`
- `g: bool`
- `b: bool`
- `a: bool`

### `Compare`

```
export open enum Compare
```

A comparison function for depth, stencil and comparison samplers.

Variants:

- `Never`
- `Less`
- `Equal`
- `LessEqual`
- `Greater`
- `NotEqual`
- `GreaterEqual`
- `Always`

### `CompareSamplerBind`

```
export struct CompareSamplerBind[const G: int, const B: int]
```

### `CompiledShader`

```
export struct CompiledShader
```

A compiler-built Mk shader: SPIR-V + DXIL bytecode plus exact reflection
and minimal required hardware capability metadata. Pass `.code` straight to
`Device.NewShader`, or use `Device.NewShaderFrom(&compiled, label)`.

Fields:

- `code: ShaderCode`
- `stage: Stage`
- `entry: str`
- `workgroup_size: [3]u32`
- `workgroup_bytes: u32`
- `immediate_size: u32`
- `bindings: []ShaderBindingInfo`
- `vertex_inputs: []ShaderVertexInputInfo`
- `uses_draw_parameters: bool`
- `uses_ray_query: bool`
- `uses_inf_nan: bool`
- `uses_f16_arith: bool`
- `uses_f16_storage: bool`
- `uses_f16_uniform: bool`
- `uses_storage_texture: bool`
- `uses_texture_3d: bool`
- `subgroup_ops: u32`

### `CompiledShader.RequiredFeatures`

```
export CompiledShader.RequiredFeatures(&self): Features
```

Returns the minimal `Features` mask required to load this compiled shader.
Callers can combine masks from several shaders with `Features.Merge` before
calling `gpu.Open`. O(1).

### `ComputeCtx`

```
export struct ComputeCtx
```

### `ComputeCtx.MemoryBarrier`

```
export gpu ComputeCtx.MemoryBarrier(self)
```

### `ComputeCtx.StorageBarrier`

```
export gpu ComputeCtx.StorageBarrier(self)
```

### `ComputeCtx.WorkgroupBarrier`

```
export gpu ComputeCtx.WorkgroupBarrier(self)
```

### `ComputePass`

```
export linear view struct ComputePass
```

A compute pass being recorded. Linear: End it.

### `ComputePass.Dispatch`

```
export ComputePass.Dispatch(mut self, x: int, y: int, z: int)
```

Dispatches x by y by z workgroups, each at most the limit. O(1); after a
build, the first dispatch that traces a top level is O(its bottom levels).

### `ComputePass.DispatchFor`

```
export ComputePass.DispatchFor(mut self, k: &Kernel, nx: int, ny: int, nz: int)
```

Dispatches enough workgroups to cover `nx` × `ny` × `nz` invocations,
rounding each dimension up by `k.workgroup_size`. Does nothing if any
dimension is <= 0.

### `ComputePass.DispatchIndirect`

```
export ComputePass.DispatchIndirect(mut self, args: &Buffer, offset: int)
```

Dispatches workgroups using a 12-byte `DispatchIndirectArgs` record stored
in `args` at `offset` (4-byte aligned). `args` must have
`BufferUsage.indirect`. O(1).

### `ComputePass.End`

```
export ComputePass.End(self)
```

Ends the pass. O(1).

### `ComputePass.PopDebugGroup`

```
export ComputePass.PopDebugGroup(mut self)
```

Closes the innermost debug group. O(1).

### `ComputePass.PushDebugGroup`

```
export ComputePass.PushDebugGroup(mut self, label: str)
```

Opens a debug group. O(label).

### `ComputePass.SetBindGroup`

```
export ComputePass.SetBindGroup(mut self, index: int, g: &BindGroup, dynamic: []u32)
```

Binds group g at index, as RenderPass.SetBindGroup.

### `ComputePass.SetImmediateTyped`

```
export ComputePass.SetImmediateTyped[T: Plain](mut self, v: &T)
```

Uploads a plain zero-padded immediate struct at offset 0 of a compute pass.

### `ComputePass.SetImmediates`

```
export ComputePass.SetImmediates(mut self, offset: int, data: []u8)
```

Sets immediates bytes at offset. O(bytes).

### `ComputePass.SetKernel`

```
export ComputePass.SetKernel(mut self, k: &Kernel)
```

Binds `k`'s compute pipeline on this compute pass. O(1).

### `ComputePass.SetPipeline`

```
export ComputePass.SetPipeline(mut self, p: &ComputePipeline)
```

Binds a compute pipeline. O(1).

### `ComputePipeline`

```
export linear struct ComputePipeline
```

A compiled compute pipeline.

### `ComputePipeline.Close`

```
export ComputePipeline.Close(self, dev: mut Device)
```

Gives the pipeline back. O(1).

### `Cos`

```
export gpu Cos(x: f32): f32
```

### `Cosh`

```
export gpu Cosh(x: f32): f32
```

### `CountOnes`

```
export gpu CountOnes(x: u32): u32
```

### `Cull`

```
export open enum Cull
```

Which faces are culled.

Variants:

- `None`
- `Front`
- `Back`

### `DataLayout`

```
export struct DataLayout
```

Where texel rows sit in a buffer. bytes_per_row is a multiple of 256.

Fields:

- `offset: int`
- `bytes_per_row: int`
- `rows_per_layer: int`

### `DebugMode`

```
export open enum DebugMode
```

What the device checks beyond the portable layer's own validation,
which is always on.

Variants:

- `Off`: Portable validation only.
- `Validate`: Also the D3D12 debug layer or the Vulkan validation layers when
  present; their errors become the device's sticky error.
- `Strict`: As Validate, the layer required (Missing(DebugLayer) without it), and
  warnings outside the documented performance-only filter fail too.

### `DefaultBottomLevelDesc`

```
export const DefaultBottomLevelDesc: BottomLevelDesc
```

No geometry yet, FastTrace, not updatable.

### `DefaultDeviceOptions`

```
export const DefaultDeviceOptions: DeviceOptions
```

Auto backend, default power, no software, DebugMode.Off, two frames in
flight, no optional features, 65,536 descriptors.

### `DefaultRenderPipeline`

```
export const DefaultRenderPipeline: RenderPipelineDesc
```

Triangle lists, no culling, counter-clockwise front, no targets, no
depth, one sample.

### `DefaultSamplerDesc`

```
export const DefaultSamplerDesc: SamplerDesc
```

Linear filtering, clamp to edge, every mip, no anisotropy, no compare.

### `DefaultSwapchainOptions`

```
export const DefaultSwapchainOptions: SwapchainOptions
```

Bgra8UnormSrgb, Fifo, 3 buffers, no copy_src.

### `DefaultTextureDesc`

```
export const DefaultTextureDesc: TextureDesc
```

A 1 by 1 Rgba8Unorm texture, one layer, one mip, one sample, sampled
and copy_dst.

### `DefaultTopLevelDesc`

```
export const DefaultTopLevelDesc: TopLevelDesc
```

One instance, FastTrace.

### `DefaultViewDesc`

```
export const DefaultViewDesc: ViewDesc
```

The whole texture in its own format.

### `Degrees`

```
export gpu Degrees(rad: f32): f32
```

### `DepthAttachment`

```
export struct DepthAttachment
```

The depth-stencil attachment of a pass. read_only: depth and stencil
are only tested, so the same view may also be bound for sampling.

Fields:

- `target: &TextureView`
- `depth_load: LoadDepth`
- `depth_store: Store`
- `stencil_load: LoadStencil`
- `stencil_store: Store`
- `read_only: bool`

### `DepthBias`

```
export struct DepthBias
```

Depth bias. clamp other than 0 needs Vulkan's depthBiasClamp (refused
as Unsupported where absent).

Fields:

- `constant: i32`
- `slope: f32`
- `clamp: f32`

### `DepthOf`

```
export DepthOf(format: TextureFormat, compare: Compare): DepthStencil
```

Depth testing with compare, writing depth, no stencil, no bias. O(1).

### `DepthStencil`

```
export struct DepthStencil
```

Depth and stencil state of a pipeline.

Fields:

- `format: TextureFormat`
- `write: bool`
- `compare: Compare`
- `stencil: ?Stencil`
- `bias: DepthBias`

### `DepthTexture2D`

```
export struct DepthTexture2D[const G: int, const B: int]
```

### `DepthTexture2D.Dimensions`

```
export gpu DepthTexture2D[G, B].Dimensions(self): Vec2u
```

### `DepthTexture2D.Load`

```
export gpu DepthTexture2D[G, B].Load(self, coord: Vec2i, mip: i32): f32
```

### `DepthTexture2D.SampleCmp`

```
export gpu DepthTexture2D[G, B].SampleCmp[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: CompareSamplerBind[SG, SB],
    uv: Vec2f,
    ref_depth: f32,
): f32
```

### `DepthTexture2D.SampleCmpLevelZero`

```
export gpu DepthTexture2D[G, B].SampleCmpLevelZero[const SG: int, const SB: int](
    self,
    smp: CompareSamplerBind[SG, SB],
    uv: Vec2f,
    ref_depth: f32,
): f32
```

### `DepthTexture2DArray`

```
export struct DepthTexture2DArray[const G: int, const B: int]
```

### `DepthTexture2DArray.Dimensions`

```
export gpu DepthTexture2DArray[G, B].Dimensions(self): Vec3u
```

### `DepthTexture2DArray.Load`

```
export gpu DepthTexture2DArray[G, B].Load(self, coord: Vec2i, layer: i32, mip: i32): f32
```

### `DepthTexture2DArray.SampleCmpLevelZero`

```
export gpu DepthTexture2DArray[G, B].SampleCmpLevelZero[const SG: int, const SB: int](
    self,
    smp: CompareSamplerBind[SG, SB],
    uv: Vec2f,
    layer: u32,
    ref_depth: f32,
): f32
```

### `DepthTextureCube`

```
export struct DepthTextureCube[const G: int, const B: int]
```

### `DepthTextureCube.SampleCmpLevelZero`

```
export gpu DepthTextureCube[G, B].SampleCmpLevelZero[const SG: int, const SB: int](
    self,
    smp: CompareSamplerBind[SG, SB],
    dir: Vec3f,
    ref_depth: f32,
): f32
```

### `Device`

```
export linear view struct Device
```

A device and its one queue. Linear: end it with Close. Send, not Share.

### `Device.Abandon`

```
export Device.Abandon(self, io: Io)
```

As Close, without the report: the error-path ending. Never fails.

### `Device.Acquire`

```
export Device.Acquire(mut self, io: Io, sc: mut Swapchain): Error!Acquired from sc
```

- Flows: The result borrows from sc.
- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Waits until a frame may start (frames in flight and the surface's
latency) and takes the next image. Errors: DeviceLost, SurfaceLost,
Canceled (repeatable: nothing taken). Suspends. Allocates nothing.

### `Device.Backend`

```
export Device.Backend(&self): Backend
```

The backend this device runs on. O(1).

### `Device.BottomLevelSizes`

```
export Device.BottomLevelSizes(&self, d: BottomLevelDesc): Error!AccelSizes
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

The memory a bottom level made with d takes, so a program can hold to a
budget before it allocates. Errors: Missing(RayQuery),
Invalid(LimitExceeded, at: geometry) for a count below one triangle, an
index count that is not whole triangles, or more than 536,870,911
triangles in all, DeviceLost, OutOfMemory. One driver query,
O(geometries); allocates only for the call.

### `Device.BufferSize`

```
export Device.BufferSize(&self, b: &Buffer): int
```

The size NewBuffer was given. O(1).

### `Device.Close`

```
export Device.Close(self, io: Io): Leaks
```

Waits for the GPU (not cancellable; after device loss the wait ends
at once), releases every object the device still owns, and the
device. O(objects); never fails.

### `Device.Encoder`

```
export Device.Encoder(mut self, label: str): Error!Encoder from self
```

- Flows: The result borrows from self.
- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Starts an encoder on a recycled command stream, and releases the closed
objects that the GPU has finished with. Errors: DeviceLost. O(1) and O(1)
for each object released; allocates only while the stream pool warms up.

### `Device.Features`

```
export Device.Features(&self): Features
```

The optional features enabled at Open. O(1).

### `Device.FormatCaps`

```
export Device.FormatCaps(&self, f: TextureFormat): FormatCaps
```

What f supports on this device, as queried at Open. O(1).

### `Device.Info`

```
export Device.Info(&self): &AdapterInfo from self
```

- Flows: The result borrows from self.

The adapter this device runs on. O(1).

### `Device.Limits`

```
export Device.Limits(&self): DeviceLimits
```

The limits this device enforces. O(1).

### `Device.LoseAt`

```
export Device.LoseAt(mut self, at: LossPoint): Invalid!void
```

- Errors: Invalid(misuse: Misuse, at: int)

For tests: loses the device at the next call at names, once, with
LossReason.Removed. From then on every call fails with DeviceLost, as
after a real loss, and Close releases the device; Submit may leave the
report to the call after it. A later LoseAt moves the point. On D3D12
other devices this process has open on the same adapter are lost too.
Errors: Invalid(BadUsage) on a device opened with DebugMode.Off. O(1).

### `Device.MapRead`

```
export Device.MapRead(mut self, io: Io, b: &Buffer, at: int, n: int): Error!Mapped from self, b
```

- Flows: The result borrows from self and b.
- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Waits until the GPU's last use of b is done and maps n bytes at at.
Errors: Invalid(BadUsage) without map_read, Invalid(RangeOutOfBounds),
DeviceLost, Canceled (repeatable). Suspends.

### `Device.MapWrite`

```
export Device.MapWrite(
    mut self,
    io: Io,
    b: &Buffer,
    at: int,
    n: int,
): Error!MappedMut from self, b
```

- Flows: The result borrows from self and b.
- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Waits until the GPU's last use of b is done and maps n bytes at at for
writing. Errors: as MapRead, with map_write.

### `Device.Memory`

```
export Device.Memory(&self): DeviceMemory
```

The memory this device holds now. Buffers and textures under 32 MiB on
Vulkan, and buffers up to 64 MiB on D3D12, lie in blocks of 64 MiB that
stay until Close; every larger one, and every D3D12 texture, has memory of
its own that goes back with it. An object closed while the GPU uses it
counts until it is released. Images of a swapchain, pipelines, descriptors
and what the driver keeps for itself are not in it. A shared buffer counts
for the writer's device until the writer is closed, then for the
reader's. O(objects); allocates nothing.

### `Device.NewBindGroup`

```
export Device.NewBindGroup(
    mut self,
    layout: &BindGroupLayout,
    entries: []BindEntry,
    label: str,
): Error!BindGroup
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a group of entries, one per layout entry. Errors:
Invalid(BindMismatch, at: entry) for a missing, extra or wrong-kind
entry, a missing usage, an unaligned offset or a range past the buffer.
O(entries) descriptor writes; allocates descriptor space.

### `Device.NewBindGroupLayout`

```
export Device.NewBindGroupLayout(
    mut self,
    entries: []LayoutEntry,
    label: str,
): Error!BindGroupLayout
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a layout. Binding numbers are unique in the group across kinds and
below 16. Errors: Invalid(BadLayout), Invalid(LimitExceeded),
Invalid(StorageWriteInRender), Missing(RayQuery) for a TopLevel entry on
a device opened without the feature. O(entries log entries); allocates
the sorted entries from the device's heap.

### `Device.NewBindGroupLayoutFrom`

```
export Device.NewBindGroupLayoutFrom(
    mut self,
    s: &CompiledShader,
    group: int,
    vis: Visibility,
    label: str,
): Error!BindGroupLayout
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Derives a `BindGroupLayout` for descriptor set `group` from `s`'s static
reflection with stage visibility `vis`. Zero heap allocations beyond the
layout itself.

### `Device.NewBottomLevel`

```
export Device.NewBottomLevel(mut self, d: BottomLevelDesc): Error!BottomLevel
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a bottom level with room for d. It holds nothing until
Encoder.BuildBottomLevel. Errors: those of BottomLevelSizes,
Invalid(LimitExceeded, at: -1) for a result past max_buffer_size,
OutOfDeviceMemory. Allocates the result bytes of device memory, and
O(geometries) from the device's heap.

### `Device.NewBuffer`

```
export Device.NewBuffer(mut self, size: int, usage: BufferUsage, label: str): Error!Buffer
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a zeroed buffer of size bytes. Errors: Invalid(BadUsage) for a
usage set the rules forbid, Missing(RayQuery) for an accel usage on a
device opened without it, Invalid(LimitExceeded), OutOfDeviceMemory,
DeviceLost. O(1) driver calls; may allocate a memory block; allocates a
slot entry from the device's heap when its table grows.

### `Device.NewComputePipeline`

```
export Device.NewComputePipeline(
    mut self,
    io: Io,
    layout: &PipelineLayout,
    cs: &Shader,
    label: str,
): Error!ComputePipeline
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a compute pipeline, as NewRenderPipeline. Also checks the
workgroup size against the limits.

### `Device.NewKernel`

```
export Device.NewKernel(
    mut self,
    io: Io,
    s: &CompiledShader,
    groups: []&BindGroupLayout,
    label: str,
): Error!Kernel
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Builds a compute `Kernel` directly from a `CompiledShader` and its bind
group layouts. Closes the intermediate `Shader` handle automatically.

### `Device.NewPipelineLayout`

```
export Device.NewPipelineLayout(
    mut self,
    groups: []&BindGroupLayout,
    immediates: int,
    label: str,
): Error!PipelineLayout
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a pipeline layout; its group layouts live while it does. Errors:
Invalid(LimitExceeded) (groups, per-stage counts, immediates). O(entries);
one root signature or VkPipelineLayout.

### `Device.NewRenderPipeline`

```
export Device.NewRenderPipeline(
    mut self,
    io: Io,
    layout: &PipelineLayout,
    vs: &Shader,
    fs: ?&Shader,
    d: RenderPipelineDesc,
): Error!RenderPipeline
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a render pipeline; layout lives while it does. fs none: depth
only. Checks the shaders' interfaces (from SPIR-V) against layout and
d. Errors: Invalid (ShaderMismatch, BlockTooLarge, StageMismatch,
FormatCapability, ...), OutOfDeviceMemory, DeviceLost, Canceled (only
while queued). The driver compiles through runtime.Blocking.

### `Device.NewSampler`

```
export Device.NewSampler(mut self, d: SamplerDesc): Error!Sampler
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a sampler. Errors: Invalid(BadUsage) (anisotropy rules),
Invalid(LimitExceeded) (the 2,048 sampler descriptors). O(1).

### `Device.NewShader`

```
export Device.NewShader(
    mut self,
    code: ShaderCode,
    stage: Stage,
    entry: str,
    label: str,
): Error!Shader
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Checks code (the SPIR-V reader walks the whole module, bounded) and keeps
the blob of this device's backend. Errors: Invalid(MissingSpirv),
Unsupported (no DXIL on D3D12), Missing(RayQuery) for a ray query shader
and Missing(Float32InfNan) for one that declares SignedZeroInfNanPreserve
on a device opened without the feature, Invalid(BadShader), also for
SPIR-V that reaches memory or acceleration structures other than through
its bindings, Invalid(UnsignedDxil), Invalid(StageMismatch). O(blob
words); Vulkan makes a VkShaderModule, D3D12 copies the DXIL into the
device's heap.

### `Device.NewShaderFrom`

```
export Device.NewShaderFrom(mut self, s: &CompiledShader, label: str): Error!Shader
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Creates a `Shader` from a compiler-built `CompiledShader`, additionally
checking its static workgroup shared-memory budget against `DeviceLimits`.

### `Device.NewSharedBuffer`

```
export Device.NewSharedBuffer(
    mut self,
    size: int,
    usage: BufferUsage,
    label: str,
): Error!(writer: SharedWriter, key: SharedKey)
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a buffer of size bytes for this device to fill and another device
of the same adapter to read. It takes three times its size: the ends
hold different buffers of three, which take turns, all zeroed at first.
usage is what both ends do with it, without map_read, map_write and the
accel usages. The writer stays with this device, and the key goes to the
task of the other one.

This device's Memory counts all three until the writer is closed, and
the reader's does from then on. When both ends are closed, a key alone
keeps the memory, and no device counts it.

Errors: Missing(SharedBuffers) on a device opened without the feature,
Invalid(BadUsage), Invalid(LimitExceeded), OutOfDeviceMemory, DeviceLost.

### `Device.NewSwapchain`

```
export Device.NewSwapchain(
    mut self,
    io: Io,
    w: &window.Window,
    o: SwapchainOptions,
): Error!Swapchain
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a swapchain on w's client area at its current size. Errors:
Unsupported (format), SurfaceLost (the window is closed), DeviceLost.
May wait for the native window thread. Counts as a user of w's native window.

### `Device.NewTexture`

```
export Device.NewTexture(mut self, d: TextureDesc): Error!Texture
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a zeroed texture by d. Errors: Invalid(FormatCapability) for a
usage the format lacks on this device, Invalid(LimitExceeded),
OutOfDeviceMemory, DeviceLost. O(1) driver calls.

### `Device.NewTopLevel`

```
export Device.NewTopLevel(mut self, d: TopLevelDesc): Error!TopLevel
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a top level with room for d.max_instances. It holds nothing until
Encoder.BuildTopLevel. Errors: those of TopLevelSizes,
Invalid(LimitExceeded) for a result past max_buffer_size,
OutOfDeviceMemory. Allocates the result bytes of device memory, and
O(max_instances) from the device's heap.

### `Device.NewTypedBuffer`

```
export Device.NewTypedBuffer[T: Plain](
    mut self,
    len: int,
    usage: BufferUsage,
    label: str,
): Error!TypedBuffer[T]
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Allocates a zeroed typed GPU buffer for `len` elements of `T`.

### `Device.NewView`

```
export Device.NewView(mut self, t: &Texture, d: ViewDesc): Error!TextureView
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a view of t. Errors: Invalid(BadView), Invalid(ViewFormatNotListed),
StaleHandle. O(1); writes descriptors.

### `Device.OpenSharedBuffer`

```
export Device.OpenSharedBuffer(
    mut self,
    key: &SharedKey,
    label: str,
): Error!SharedReader
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Opens the reading end of the shared buffer that key came with. A key
opens one again after the last was closed, for example with a new device
after a lost one, and the new reader finds the newest content.

Errors: Missing(SharedBuffers) on a device opened without the feature,
Invalid(AdapterMismatch) on another adapter or driver than the writer's,
Invalid(ReaderOpen) while there is a reader or the GPU has not finished
with a closed one, OutOfDeviceMemory, DeviceLost. On the first two the way
through the host is left: MapRead there, WriteBuffer here.

### `Device.Present`

```
export Device.Present(mut self, io: Io, t: SurfaceTexture): Error!Presented
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Presents t, after the last submission that rendered to it. Errors:
DeviceLost, SurfaceLost; on an error t is still the caller's. Not a
cancellation point. O(1) driver calls on the system stack.

### `Device.ReadTexture`

```
export Device.ReadTexture(
    mut self,
    a: &Arena,
    io: Io,
    src: TextureRegion,
    size: Extent,
): Error![]u8 from a
```

- Flows: The result borrows from a.
- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Reads a texture region into a, tight rows: a staging buffer, one
submission and a wait. For tests and screenshots. Errors: Invalid,
DeviceLost, Canceled (repeatable). O(bytes); allocates the result in a.

### `Device.ReadTyped`

```
export Device.ReadTyped[T: Plain](
    mut self,
    io: Io,
    src: &TypedBuffer[T],
    elem_offset: int,
    dst: mut []T,
): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Reads `dst.Len()` elements from `src` starting at `elem_offset` into `dst`,
using a temporary staging buffer and waiting for GPU completion. `src` must
have `BufferUsage.copy_src`.

### `Device.Resize`

```
export Device.Resize(mut self, io: Io, sc: mut Swapchain, width: int, height: int): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Recreates the images at width by height once the GPU and presentation
engine are done with them. Errors: DeviceLost, SurfaceLost, Canceled
(repeatable). Suspends.

### `Device.SwapchainInfo`

```
export Device.SwapchainInfo(&self, sc: &Swapchain): SwapchainInfo
```

What sc was granted. O(1).

### `Device.TakeMessages`

```
export Device.TakeMessages(mut self, a: &Arena): OutOfMemory!List[Message] from a
```

- Flows: The result borrows from a.
- Errors: OutOfMemory

Takes the messages recorded so far (at most 256 kept; Leaks counts the
rest). O(messages); allocates their text in a.

### `Device.TopLevelSizes`

```
export Device.TopLevelSizes(&self, d: TopLevelDesc): Error!AccelSizes
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

The memory a top level made with d takes. Errors: Missing(RayQuery),
Invalid(LimitExceeded), DeviceLost, OutOfMemory. One driver query, O(1);
allocates only for the call.

### `Device.UploadTyped`

```
export Device.UploadTyped[T: Plain](
    mut self,
    xs: []T,
    usage: BufferUsage,
    label: str,
): Error!TypedBuffer[T]
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Allocates a typed GPU buffer (adding `copy_dst`) and stages `xs` into it.

### `Device.WaitIdle`

```
export Device.WaitIdle(mut self, io: Io): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Waits until the GPU has finished every submission. Errors: DeviceLost,
Canceled (repeatable). Suspends; holds no thread.

### `Device.WriteBuffer`

```
export Device.WriteBuffer(mut self, b: &Buffer, at: int, data: []u8): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Copies data into the upload ring; the copy runs before the next
submission's commands. Errors: Invalid (range, usage), OutOfDeviceMemory.
O(bytes).

### `Device.WriteTexture`

```
export Device.WriteTexture(mut self, dst: TextureRegion, data: []u8, size: Extent): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Copies tight rows of data into a texture region before the next
submission's commands. O(bytes): repacks rows to 256-byte pitch.

### `Device.WriteTyped`

```
export Device.WriteTyped[T: Plain](
    mut self,
    dst: &TypedBuffer[T],
    elem_offset: int,
    xs: []T,
): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Stages `xs` into `dst` starting at element `elem_offset`.

### `DeviceLimits`

```
export struct DeviceLimits
```

Limits the portable layer enforces: the smaller of the adapter's and
the portable maxima, except where a field says otherwise. Plain.

Fields:

- `max_texture_size: int`
- `max_texture_layers: int`
- `max_bind_groups: int`
- `max_bindings_per_group: int`
- `max_dynamic_uniforms: int`
- `max_immediates: int`
- `max_vertex_buffers: int`
- `max_vertex_attributes: int`
- `max_vertex_stride: int`
- `max_color_targets: int`
- `uniform_offset_align: int`
- `storage_offset_align: int`
- `max_uniform_binding: int`
- `max_storage_binding: int`: The adapter's own on Vulkan, at least 128 MiB; 128 MiB on D3D12.
- `max_buffer_size: int`: Of a buffer and of an acceleration structure. The adapter's own, at
  least 256 MiB and below 4 GiB (at least 1 GiB on Vulkan).
- `max_uniforms_per_stage: int`
- `max_storage_per_stage: int`
- `max_textures_per_stage: int`
- `max_samplers_per_stage: int`
- `max_sampler_descriptors: int`
- `max_workgroup_size_x: int`
- `max_workgroup_size_y: int`
- `max_workgroup_size_z: int`
- `max_workgroup_invocations: int`
- `max_workgroups_per_dimension: int`
- `max_workgroup_storage: int`
- `max_texture_size_3d: int`: Maximum width, height, and depth of a 3D texture.
- `subgroup_min_size: int`: Minimum subgroup / wave lane count supported on this device (0 if unknown).
- `subgroup_max_size: int`: Maximum subgroup / wave lane count supported on this device (0 if unknown).
- `subgroup_stages_mask: u32`: Bitmask of stages supporting subgroup operations (1=VS, 2=FS, 4=CS).
- `subgroup_ops_mask: u32`: Bitmask of supported subgroup operation classes (`SubgroupOp*`).

### `DeviceLost`

```
export error DeviceLost(reason: LossReason)
```

The device stopped: removed, reset, hung, or a driver fault. Every later
fallible call of the device returns it; every Close still releases.

### `DeviceMemory`

```
export struct DeviceMemory
```

What Device.Memory found: the adapter's own memory, and memory shared
with the processor. An adapter without memory of its own may count all of
it as either.

Fields:

- `local: MemoryUse`
- `shared: MemoryUse`

### `DeviceOptions`

```
export struct DeviceOptions
```

How Open chooses and makes a device. Start from DefaultDeviceOptions
and assign the fields you change.

Fields:

- `backend: Backend`
- `power: Power`
- `software: bool`: Only a software adapter qualifies.
- `adapter: ?AdapterId`: some: exactly this adapter (from Adapters); NoAdapter when it is gone.
- `debug: DebugMode`
- `frames_in_flight: int`: Frames the CPU may record ahead of the GPU before Acquire waits: 1 to 3.
- `features: Features`: Optional features; Open fails with Missing when the adapter lacks one.
- `descriptors: int`: Shader-visible CBV/SRV/UAV descriptors the device reserves (D3D12)
  or sizes its pools for (Vulkan).

### `DispatchIndirectArgs`

```
export struct DispatchIndirectArgs
```

Fields:

- `x: u32`
- `y: u32`
- `z: u32`

### `DontUnroll`

```
export gpu DontUnroll() {}
```

Advises the GPU backend compiler not to unroll the immediately enclosing
loop (emits SPIR-V `LoopControl.DontUnroll` and HLSL `[loop]`). No-op on CPU.

### `DrawIndexedIndirectArgs`

```
export struct DrawIndexedIndirectArgs
```

Fields:

- `index_count: u32`
- `instance_count: u32`
- `first_index: u32`
- `base_vertex: i32`
- `first_instance: u32`

### `DrawIndirectArgs`

```
export struct DrawIndirectArgs
```

Fields:

- `vertex_count: u32`
- `instance_count: u32`
- `first_vertex: u32`
- `first_instance: u32`

### `Driver`

```
export error Driver(code: i64, call: Call)
```

A driver result no other member covers: the HRESULT or VkResult, and the call.

### `DynamicUniform`

```
export struct DynamicUniform[const G: int, const B: int, T: Plain]
```

### `DynamicUniform.Get`

```
export gpu DynamicUniform[G, B, T].Get(&self): T
```

- Flows: The result borrows what self refers to; self is free after the call.

### `Encoder`

```
export linear view struct Encoder
```

Records commands for one submission. Linear: Submit or Abandon.

### `Encoder.Abandon`

```
export Encoder.Abandon(self)
```

Drops what was recorded and recycles the stream. Never fails. O(1).

### `Encoder.BuildBottomLevel`

```
export Encoder.BuildBottomLevel(
    mut self,
    b: &BottomLevel,
    geometries: []TriangleGeometry,
    scratch: &Buffer,
    scratch_at: int,
): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Builds b from geometries, replacing what it held: geometries may differ in
number, counts and connectivity from the last build, within what b was made
for. Reads the buffers when the GPU runs it, after every earlier command of
the stream that writes them. scratch has accel_scratch usage and
build_scratch bytes free at scratch_at, a multiple of 256; later builds may
use the same bytes. Every top level that holds b must be built again before
it is traced.
Errors, before anything is recorded: Invalid(misuse, at), at the geometry
or -1: StaleHandle, LimitExceeded (counts past the reservation),
BadUsage, AlignmentOffset, BadLayout (stride), RangeOutOfBounds;
DeviceLost; OutOfMemory, after which Submit refuses the stream.
O(geometries); allocates only while the stream warms up.

### `Encoder.BuildTopLevel`

```
export Encoder.BuildTopLevel(
    mut self,
    t: &TopLevel,
    instances: []Instance,
    scratch: &Buffer,
    scratch_at: int,
): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Builds t from instances, replacing what it held; with none, every ray
misses. t keeps each bottom level alive until its next build or its end.
scratch and scratch_at are as in BuildBottomLevel, with t's build_scratch.
Errors, before anything is recorded: Invalid(misuse, at), at the instance
or -1: StaleHandle, LimitExceeded (more than max_instances, or an index
past 24 bits), NotBuilt (a bottom level), BadTransform, BadUsage,
AlignmentOffset, RangeOutOfBounds; DeviceLost; OutOfDeviceMemory;
OutOfMemory, after which Submit refuses the stream. O(instances): copies
64 bytes of each into the upload ring; allocates only during warm-up.

### `Encoder.ClearBuffer`

```
export Encoder.ClearBuffer(mut self, b: &Buffer, at: int, n: int)
```

Fills n bytes with zeros. O(1).

### `Encoder.ComputePass`

```
export Encoder.ComputePass(mut self, label: str): ComputePass from self
```

- Flows: The result borrows from self.

Begins a compute pass. O(1).

### `Encoder.CopyBuffer`

```
export Encoder.CopyBuffer(mut self, src: &Buffer, src_at: int, dst: &Buffer, dst_at: int, n: int)
```

Copies n bytes. A misuse is recorded and returned by Submit. O(1).

### `Encoder.CopyBufferToTexture`

```
export Encoder.CopyBufferToTexture(
    mut self,
    src: &Buffer,
    layout: DataLayout,
    dst: TextureRegion,
    size: Extent,
)
```

Copies buffer rows into a texture region. O(1).

### `Encoder.CopyTexture`

```
export Encoder.CopyTexture(mut self, src: TextureRegion, dst: TextureRegion, size: Extent)
```

Copies between textures of one format. O(1).

### `Encoder.CopyTextureToBuffer`

```
export Encoder.CopyTextureToBuffer(
    mut self,
    src: TextureRegion,
    dst: &Buffer,
    layout: DataLayout,
    size: Extent,
)
```

Copies a texture region into buffer rows. O(1).

### `Encoder.PopDebugGroup`

```
export Encoder.PopDebugGroup(mut self)
```

Closes the innermost debug group. O(1).

### `Encoder.PushDebugGroup`

```
export Encoder.PushDebugGroup(mut self, label: str)
```

Opens a debug group (a PIX event, a debug-utils label). O(label).

### `Encoder.RenderPass`

```
export Encoder.RenderPass(mut self, d: &PassDesc): RenderPass from self
```

- Flows: The result borrows from self.

Begins a render pass; viewport and scissor are the attachments' extent,
blend constant 0, stencil reference 0. Misuse (ExtentMismatch, stale
views) is recorded and returned by Submit. O(attachments). Allocates
nothing.

### `Encoder.Submit`

```
export Encoder.Submit(self): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Hands the stream to the driver: replays it into a native command list
on the system stack and executes it after every Device write made since
the last submission. Fails only before it changes anything: with the
first misuse recorded (Invalid(misuse, at: command index)), StaleHandle,
or DeviceLost; the encoder is then still the caller's. Driver errors
found after execution become the device's sticky error. O(commands);
never waits. Allocates nothing after warm-up while at most 16 submissions
are unfinished; each one more keeps a small record in the device's heap.

### `Encoder.UpdateBottomLevel`

```
export Encoder.UpdateBottomLevel(
    mut self,
    b: &BottomLevel,
    geometries: []TriangleGeometry,
    scratch: &Buffer,
    scratch_at: int,
): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Moves the vertices of b's last build to new positions, in update_scratch
bytes: cheaper than a build, but rays slow down as the shape drifts from
the built one. The geometries have the counts of the last build and the
same index values; buffers, offsets and strides may differ.
Errors: those of BuildBottomLevel, NotUpdatable, NotBuilt, and
GeometryMismatch, at the geometry or -1, for other counts. O(geometries);
allocates only while the stream warms up.

### `Encoder.WriteBuffer`

```
export Encoder.WriteBuffer(mut self, dst: &Buffer, at: int, data: []u8): Error!void
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Copies data into the upload ring now, and records its copy at this
point of the stream. Errors: OutOfDeviceMemory. O(bytes).

### `Error`

```
export open type Error = Unsupported | NoAdapter | Missing | DeviceLost | OutOfDeviceMemory | OutOfMemory | Invalid | SurfaceLost | Driver | Canceled
```

Every error std.gpu returns.

### `Exp`

```
export gpu Exp(x: f32): f32
```

### `Exp2`

```
export gpu Exp2(x: f32): f32
```

### `Extent`

```
export struct Extent
```

A copy's size in texels and layers.

Fields:

- `width: int`
- `height: int`
- `layers: int`

### `F16`

```
export struct F16
```

IEEE-754 binary16 (half-precision) floating-point scalar.

Fields:

- `bits: u16`

### `F16.Abs`

```
export gpu F16.Abs(self): F16
```

### `F16.Add`

```
export gpu F16.Add(self, o: F16): F16
```

### `F16.Clamp`

```
export gpu F16.Clamp(self, lo: F16, hi: F16): F16
```

### `F16.Div`

```
export gpu F16.Div(self, o: F16): F16
```

### `F16.Eq`

```
export gpu F16.Eq(self, o: F16): bool
```

### `F16.Fma`

```
export gpu F16.Fma(self, b: F16, c: F16): F16
```

### `F16.FromBits`

```
export gpu F16.FromBits(bits: u16): F16
```

Construct an F16 directly from its IEEE-754 binary16 bit pattern.

### `F16.FromF32`

```
export gpu F16.FromF32(x: f32): F16
```

Convert an f32 to IEEE-754 binary16 with round-to-nearest-even.

### `F16.Ge`

```
export gpu F16.Ge(self, o: F16): bool
```

### `F16.Gt`

```
export gpu F16.Gt(self, o: F16): bool
```

### `F16.Le`

```
export gpu F16.Le(self, o: F16): bool
```

### `F16.Lt`

```
export gpu F16.Lt(self, o: F16): bool
```

### `F16.Max`

```
export gpu F16.Max(self, o: F16): F16
```

### `F16.Min`

```
export gpu F16.Min(self, o: F16): F16
```

### `F16.Mul`

```
export gpu F16.Mul(self, o: F16): F16
```

### `F16.Ne`

```
export gpu F16.Ne(self, o: F16): bool
```

### `F16.Neg`

```
export gpu F16.Neg(self): F16
```

### `F16.Sub`

```
export gpu F16.Sub(self, o: F16): F16
```

### `F16.ToBits`

```
export gpu F16.ToBits(self): u16
```

Return the raw IEEE-754 binary16 bit pattern.

### `F16.ToF32`

```
export gpu F16.ToF32(self): f32
```

Convert an IEEE-754 binary16 value losslessly to f32.

### `F16BitsToF32`

```
export gpu F16BitsToF32(bits: u32): f32
```

Converts IEEE 754 binary16 bits in the low 16 bits of a u32 to f32 without
requiring native ShaderF16 hardware capability.

### `F16ToBits`

```
export gpu F16ToBits(x: F16): u16
```

### `F32ToBits`

```
export gpu F32ToBits(x: f32): u32
```

### `F32ToF16Bits`

```
export gpu F32ToF16Bits(x: f32): u32
```

Converts f32 to IEEE 754 binary16 bits in the low 16 bits of a u32 without
requiring native ShaderF16 hardware capability.

### `Feature`

```
export open enum Feature
```

Optional capabilities DeviceOptions.features can ask for.

Variants:

- `TextureCompressionBc`
- `DepthClipControl`
- `Float32Filterable`
- `SamplerAnisotropy`
- `RayQuery`
- `Float32InfNan`
- `SharedBuffers`
- `ShaderF16`: Native 16-bit floating-point arithmetic (`f16` / `Vec*h`).
- `Storage16Bit`: 16-bit loads and stores in storage and uniform buffers.
- `SubgroupBasic`: Basic subgroup identity and barrier operations.
- `SubgroupVote`: Subgroup vote operations (`All`, `Any`, `AllEq`).
- `SubgroupArithmetic`: Subgroup arithmetic reductions and prefix scans.
- `SubgroupBallot`: Subgroup ballot and broadcast operations.
- `SubgroupShuffle`: Subgroup general shuffle operations.
- `SubgroupShuffleRelative`: Subgroup relative shuffle (up/down) operations.
- `SubgroupClustered`: Subgroup clustered operations.
- `SubgroupQuad`: Subgroup quad operations.
- `DebugLayer`: The D3D12 debug layer or the Vulkan validation layers, for DebugMode.Strict.

### `Features`

```
export struct Features
```

Optional capabilities, each false unless asked for and present.
Start from NoFeatures and set fields.

Fields:

- `texture_compression_bc: bool`
- `depth_clip_control: bool`
- `float32_filterable: bool`
- `sampler_anisotropy: bool`
- `ray_query: bool`: Acceleration structures, and ray queries on them in compute shaders.
  Requires Vulkan ray queries or Direct3D 12 with DXR Tier 1.1.
- `float32_inf_nan: bool`: Infinities, NaN and the sign of zero keep their meaning in 32-bit
  arithmetic, in shaders whose SPIR-V declares the execution mode
  SignedZeroInfNanPreserve for 32 bits. Without it a driver may take
  them to be absent, and then a test for them says what it likes.
  Vulkan only: D3D12 has nothing to ask and reports it missing.
- `shared_buffers: bool`: Buffers shared with another device of the same adapter
  (Device.NewSharedBuffer, Device.OpenSharedBuffer); both devices ask
  for it. Vulkan on Windows and Linux only today: everything else
  reports it missing.
- `shader_f16: bool`: Native 16-bit floating-point arithmetic (`f16`, `Vec2h`, `Vec3h`, `Vec4h`).
- `storage_16bit: bool`: 16-bit scalar/vector loads and stores in storage and uniform buffers.
- `subgroup_basic: bool`: Basic subgroup / wave identity and barriers.
- `subgroup_vote: bool`: Subgroup / wave vote operations (`WaveAll`, `WaveAny`, `WaveAllEq`).
- `subgroup_arithmetic: bool`: Subgroup / wave arithmetic reductions and prefix scans.
- `subgroup_ballot: bool`: Subgroup / wave ballot and broadcast operations.
- `subgroup_shuffle: bool`: Subgroup / wave general shuffle operations.
- `subgroup_shuffle_relative: bool`: Subgroup / wave relative shuffle operations.
- `subgroup_clustered: bool`: Subgroup / wave clustered operations.
- `subgroup_quad: bool`: Subgroup / wave quad operations.

### `Features.Merge`

```
export Features.Merge(&self, other: Features): Features
```

Returns the union (logical OR) of two optional feature sets. O(1).

### `Filter`

```
export open enum Filter
```

Texel filtering.

Variants:

- `Nearest`
- `Linear`

### `FirstBitHigh`

```
export gpu FirstBitHigh(x: u32): u32
```

### `FirstBitLow`

```
export gpu FirstBitLow(x: u32): u32
```

### `Flat`

```
export struct Flat[T]
```

Fields:

- `val: T`

### `Float16x2`

```
export struct Float16x2
```

Fields:

- `x: F16`
- `y: F16`

### `Float16x2.ToVec2f`

```
export gpu Float16x2.ToVec2f(self): Vec2f
```

### `Float16x4`

```
export struct Float16x4
```

Fields:

- `x: F16`
- `y: F16`
- `z: F16`
- `w: F16`

### `Float16x4.ToVec4f`

```
export gpu Float16x4.ToVec4f(self): Vec4f
```

### `Floor`

```
export gpu Floor(x: f32): f32
```

### `Fma`

```
export gpu Fma(a: f32, b: f32, c: f32): f32
```

### `FmtR32Float`

```
export struct FmtR32Float
```

### `FmtR32Sint`

```
export struct FmtR32Sint
```

### `FmtR32Uint`

```
export struct FmtR32Uint
```

### `FmtRg32Float`

```
export struct FmtRg32Float
```

### `FmtRg32Uint`

```
export struct FmtRg32Uint
```

### `FmtRgba16Float`

```
export struct FmtRgba16Float
```

### `FmtRgba16Sint`

```
export struct FmtRgba16Sint
```

### `FmtRgba16Uint`

```
export struct FmtRgba16Uint
```

### `FmtRgba32Float`

```
export struct FmtRgba32Float
```

### `FmtRgba32Uint`

```
export struct FmtRgba32Uint
```

### `FmtRgba8Sint`

```
export struct FmtRgba8Sint
```

### `FmtRgba8Snorm`

```
export struct FmtRgba8Snorm
```

### `FmtRgba8Uint`

```
export struct FmtRgba8Uint
```

### `FmtRgba8Unorm`

```
export struct FmtRgba8Unorm
```

### `FormatCaps`

```
export struct FormatCaps
```

What one format supports on one device, read from the driver at Open.

Fields:

- `sampled: bool`
- `filterable: bool`
- `render_target: bool`
- `blendable: bool`
- `multisample: bool`
- `resolve: bool`
- `depth_stencil: bool`
- `storage: bool`

### `Fract`

```
export gpu Fract(x: f32): f32
```

### `FragCoord`

```
export struct FragCoord
```

Fragment screen-space position: (pixel_x + 0.5, pixel_y + 0.5, depth, clip_w).
Both Vulkan and D3D12 supply clip_w in `.w` (Vulkan 1/w is reciprocated).

Fields:

- `xyzw: Vec4f`

### `FragDepth`

```
export struct FragDepth
```

Fields:

- `val: f32`

### `FragmentCtx`

```
export struct FragmentCtx
```

### `FragmentCtx.Discard`

```
export gpu FragmentCtx.Discard(self): never
```

### `FragmentCtx.Dpdx`

```
export gpu FragmentCtx.Dpdx(self, v: f32): f32
```

### `FragmentCtx.Dpdx2`

```
export gpu FragmentCtx.Dpdx2(self, v: Vec2f): Vec2f
```

### `FragmentCtx.Dpdx3`

```
export gpu FragmentCtx.Dpdx3(self, v: Vec3f): Vec3f
```

### `FragmentCtx.DpdxCoarse`

```
export gpu FragmentCtx.DpdxCoarse(self, v: f32): f32
```

### `FragmentCtx.DpdxFine`

```
export gpu FragmentCtx.DpdxFine(self, v: f32): f32
```

### `FragmentCtx.Dpdy`

```
export gpu FragmentCtx.Dpdy(self, v: f32): f32
```

### `FragmentCtx.Dpdy2`

```
export gpu FragmentCtx.Dpdy2(self, v: Vec2f): Vec2f
```

### `FragmentCtx.Dpdy3`

```
export gpu FragmentCtx.Dpdy3(self, v: Vec3f): Vec3f
```

### `FragmentCtx.DpdyCoarse`

```
export gpu FragmentCtx.DpdyCoarse(self, v: f32): f32
```

### `FragmentCtx.DpdyFine`

```
export gpu FragmentCtx.DpdyFine(self, v: f32): f32
```

### `FragmentCtx.Fwidth`

```
export gpu FragmentCtx.Fwidth(self, v: f32): f32
```

### `FragmentCtx.FwidthCoarse`

```
export gpu FragmentCtx.FwidthCoarse(self, v: f32): f32
```

### `FragmentCtx.FwidthFine`

```
export gpu FragmentCtx.FwidthFine(self, v: f32): f32
```

### `FrontFace`

```
export open enum FrontFace
```

Which winding is the front, in framebuffer space with Y down.

Variants:

- `Ccw`
- `Cw`

### `FrontFacing`

```
export struct FrontFacing
```

Fields:

- `value: bool`

### `GlobalId`

```
export struct GlobalId
```

Fields:

- `xyz: Vec3u`

### `GlobalId.X`

```
export gpu GlobalId.X(self): u32
```

### `GlobalId.Y`

```
export gpu GlobalId.Y(self): u32
```

### `GlobalId.Z`

```
export gpu GlobalId.Z(self): u32
```

### `HalfPiF32`

```
export const HalfPiF32: f32 = 1.57079637
```

### `I32ToBits`

```
export gpu I32ToBits(x: i32): u32
```

### `IeeeFloatCtx`

```
export struct IeeeFloatCtx
```

Opts this shader entry point into IEEE-754 32-bit Inf/NaN/signed-zero
preservation (`SignedZeroInfNanPreserve`), requiring `Features.float32_inf_nan`.

### `Immediate`

```
export struct Immediate[T: Plain]
```

### `Immediate.Get`

```
export gpu Immediate[T].Get(&self): T
```

- Flows: The result borrows what self refers to; self is free after the call.

### `IndexFormat`

```
export open enum IndexFormat
```

The index formats.

Variants:

- `Uint16`
- `Uint32`

### `Instance`

```
export struct Instance
```

One placed bottom level.

Fields:

- `transform: [12]f32`: Object to world, three rows of four: the fourth column is the
  translation. Finite and not singular.
- `index: u32`: What the shader reads as the instance ID: below 16,777,216.
- `mask: u8`: A ray sees the instance when its own mask shares a bit with this one.
- `bottom: &BottomLevel`

### `InstanceId`

```
export struct InstanceId
```

Fields:

- `value: u32`

### `InstanceVertex`

```
export struct InstanceVertex[const Slot: int, V]
```

Fields:

- `val: V`

### `InvSqrt`

```
export gpu InvSqrt(x: f32): f32
```

### `Invalid`

```
export error Invalid(misuse: Misuse, at: int)
```

A use the rules forbid, found before anything reached the driver. at is
the entry index or command index the misuse was found at, or -1.

### `IsFinite`

```
export gpu IsFinite(x: f32): bool
```

### `IsInf`

```
export gpu IsInf(x: f32): bool
```

### `IsNan`

```
export gpu IsNan(x: f32): bool
```

### `Kernel`

```
export linear struct Kernel
```

A compiled compute kernel bundling its `PipelineLayout`, `ComputePipeline`,
and declared workgroup dimensions. Linear: end it with `Close(mut dev)`.

Fields:

- `workgroup_size: [3]u32`

### `Kernel.Close`

```
export Kernel.Close(self, dev: mut Device)
```

Releases the compute pipeline and pipeline layout on `dev`. O(1).

### `LayoutEntry`

```
export struct LayoutEntry
```

One binding of a layout: its number (the HLSL register number), its
stages and its kind.

Fields:

- `binding: int`
- `visibility: Visibility`
- `kind: BindingKind`

### `LeadingZeros`

```
export gpu LeadingZeros(x: u32): u32
```

### `Leaks`

```
export struct Leaks
```

What a device still held at Close, and the debug messages it saw.

Fields:

- `native: int`: Native objects the backend still counted after releasing.
- `errors: int`
- `warnings: int`

### `Lerp`

```
export gpu Lerp(a: f32, b: f32, t: f32): f32
```

### `Load`

```
export enum Load
```

What a colour attachment holds when the pass begins. Clear values are
f64 so every R32Uint and R32Sint value clears exactly.

Variants:

- `Clear(r: f64, g: f64, b: f64, a: f64)`
- `Keep`
- `DontCare`

### `LoadDepth`

```
export enum LoadDepth
```

What a depth aspect holds when the pass begins.

Variants:

- `Clear(depth: f32)`
- `Keep`
- `DontCare`

### `LoadStencil`

```
export enum LoadStencil
```

What a stencil aspect holds when the pass begins.

Variants:

- `Clear(value: u32)`
- `Keep`
- `DontCare`

### `LocalId`

```
export struct LocalId
```

Fields:

- `xyz: Vec3u`

### `LocalIndex`

```
export struct LocalIndex
```

Fields:

- `value: u32`

### `Log`

```
export gpu Log(x: f32): f32
```

### `Log2`

```
export gpu Log2(x: f32): f32
```

### `LossPoint`

```
export open enum LossPoint
```

Where Device.LoseAt loses the device.

Variants:

- `Allocation`: In the next NewBuffer, NewTexture, NewBottomLevel, NewTopLevel,
  NewSharedBuffer or OpenSharedBuffer.
- `Submit`: In the next Encoder.Submit, before the GPU gets the commands.
- `Completion`: In the next WaitIdle, MapRead, MapWrite, ReadTexture or
  SharedWriter.Publish: the submissions before it were accepted, their
  results never arrive.

### `LossReason`

```
export open enum LossReason
```

Why a device was lost, as far as the driver says.

Variants:

- `Hung`
- `Reset`
- `Removed`
- `DriverInternal`
- `OutOfMemory`
- `Unknown`

### `Mapped`

```
export linear view struct Mapped
```

A readable mapped range. Linear: Unmap it.

### `Mapped.Bytes`

```
export Mapped.Bytes(&self): []u8 from self
```

- Flows: The result borrows from self.

The mapped bytes, valid until Unmap. O(1).

### `Mapped.Unmap`

```
export Mapped.Unmap(self)
```

Ends the mapping. O(1).

### `MappedMut`

```
export linear view struct MappedMut
```

A writable mapped range. Linear: Unmap it.

### `MappedMut.Bytes`

```
export MappedMut.Bytes(mut self): mut []u8 from self
```

- Flows: The result borrows from self.

The mapped bytes, writable until Unmap. O(1).

### `MappedMut.Unmap`

```
export MappedMut.Unmap(self)
```

Ends the mapping; the writes are visible to the next submission. O(1).

### `Mat2f`

```
export struct Mat2f
```

Fields:

- `r0: Vec2f`
- `r1: Vec2f`

### `Mat2f.Abs`

```
export gpu Mat2f.Abs(self): Mat2f
```

### `Mat2f.Determinant`

```
export gpu Mat2f.Determinant(self): f32
```

### `Mat2f.Identity`

```
export gpu Mat2f.Identity(): Mat2f
```

### `Mat2f.Inverse`

```
export gpu Mat2f.Inverse(self): Mat2f
```

### `Mat2f.Mul`

```
export gpu Mat2f.Mul(self, o: Mat2f): Mat2f
```

### `Mat2f.MulElem`

```
export gpu Mat2f.MulElem(self, o: Mat2f): Mat2f
```

### `Mat2f.MulVec`

```
export gpu Mat2f.MulVec(self, v: Vec2f): Vec2f
```

### `Mat2f.Transpose`

```
export gpu Mat2f.Transpose(self): Mat2f
```

### `Mat2f.VecMul`

```
export gpu Mat2f.VecMul(v: Vec2f, m: Mat2f): Vec2f
```

### `Mat3f`

```
export struct Mat3f
```

Fields:

- `r0: Vec3f`
- `r1: Vec3f`
- `r2: Vec3f`

### `Mat3f.Abs`

```
export gpu Mat3f.Abs(self): Mat3f
```

### `Mat3f.Determinant`

```
export gpu Mat3f.Determinant(self): f32
```

### `Mat3f.Identity`

```
export gpu Mat3f.Identity(): Mat3f
```

### `Mat3f.Inverse`

```
export gpu Mat3f.Inverse(self): Mat3f
```

### `Mat3f.Mul`

```
export gpu Mat3f.Mul(self, o: Mat3f): Mat3f
```

### `Mat3f.MulElem`

```
export gpu Mat3f.MulElem(self, o: Mat3f): Mat3f
```

### `Mat3f.MulVec`

```
export gpu Mat3f.MulVec(self, v: Vec3f): Vec3f
```

### `Mat3f.Transpose`

```
export gpu Mat3f.Transpose(self): Mat3f
```

### `Mat3f.VecMul`

```
export gpu Mat3f.VecMul(v: Vec3f, m: Mat3f): Vec3f
```

### `Mat3x4f`

```
export struct Mat3x4f
```

3x4 affine row-major matrix, matching hardware ray-tracing instance
transforms (ObjectToWorld3x4 / WorldToObject3x4).

Fields:

- `r0: Vec4f`
- `r1: Vec4f`
- `r2: Vec4f`

### `Mat3x4f.Abs`

```
export gpu Mat3x4f.Abs(self): Mat3x4f
```

### `Mat3x4f.Identity`

```
export gpu Mat3x4f.Identity(): Mat3x4f
```

### `Mat3x4f.MulDir`

```
export gpu Mat3x4f.MulDir(self, d: Vec3f): Vec3f
```

### `Mat3x4f.MulElem`

```
export gpu Mat3x4f.MulElem(self, o: Mat3x4f): Mat3x4f
```

### `Mat3x4f.MulPoint`

```
export gpu Mat3x4f.MulPoint(self, p: Vec3f): Vec3f
```

### `Mat3x4f.MulVec4`

```
export gpu Mat3x4f.MulVec4(self, v: Vec4f): Vec3f
```

### `Mat3x4f.Translation`

```
export gpu Mat3x4f.Translation(self): Vec3f
```

### `Mat3x4f.Upper3`

```
export gpu Mat3x4f.Upper3(self): Mat3f
```

### `Mat4f`

```
export struct Mat4f
```

Fields:

- `r0: Vec4f`
- `r1: Vec4f`
- `r2: Vec4f`
- `r3: Vec4f`

### `Mat4f.Abs`

```
export gpu Mat4f.Abs(self): Mat4f
```

### `Mat4f.Determinant`

```
export gpu Mat4f.Determinant(self): f32
```

### `Mat4f.Identity`

```
export gpu Mat4f.Identity(): Mat4f
```

### `Mat4f.Inverse`

```
export gpu Mat4f.Inverse(self): Mat4f
```

### `Mat4f.LookAtRh`

```
export gpu Mat4f.LookAtRh(eye: Vec3f, target: Vec3f, up: Vec3f): Mat4f
```

Right-handed look-at view matrix.

### `Mat4f.Mul`

```
export gpu Mat4f.Mul(self, o: Mat4f): Mat4f
```

### `Mat4f.MulElem`

```
export gpu Mat4f.MulElem(self, o: Mat4f): Mat4f
```

### `Mat4f.MulVec`

```
export gpu Mat4f.MulVec(self, v: Vec4f): Vec4f
```

### `Mat4f.OrthoRhZo`

```
export gpu Mat4f.OrthoRhZo(left: f32, right: f32, bottom: f32, top: f32, near: f32, far: f32): Mat4f
```

Right-handed orthographic projection mapping [near, far] to clip depth [0, 1].

### `Mat4f.PerspectiveLhZo`

```
export gpu Mat4f.PerspectiveLhZo(fov_y: f32, aspect: f32, near: f32, far: f32): Mat4f
```

Left-handed perspective projection mapping [near, far] to clip depth [0, 1].

### `Mat4f.PerspectiveRhZo`

```
export gpu Mat4f.PerspectiveRhZo(fov_y: f32, aspect: f32, near: f32, far: f32): Mat4f
```

Right-handed perspective projection mapping [near, far] to clip depth [0, 1].

### `Mat4f.RotateX`

```
export gpu Mat4f.RotateX(rad: f32): Mat4f
```

### `Mat4f.RotateY`

```
export gpu Mat4f.RotateY(rad: f32): Mat4f
```

### `Mat4f.RotateZ`

```
export gpu Mat4f.RotateZ(rad: f32): Mat4f
```

### `Mat4f.Scale`

```
export gpu Mat4f.Scale(s: Vec3f): Mat4f
```

### `Mat4f.Translate`

```
export gpu Mat4f.Translate(t: Vec3f): Mat4f
```

### `Mat4f.Transpose`

```
export gpu Mat4f.Transpose(self): Mat4f
```

### `Mat4f.Upper3`

```
export gpu Mat4f.Upper3(self): Mat3f
```

### `Mat4f.VecMul`

```
export gpu Mat4f.VecMul(v: Vec4f, m: Mat4f): Vec4f
```

### `Max`

```
export gpu Max(a: f32, b: f32): f32
```

### `MaxI32`

```
export gpu MaxI32(a: i32, b: i32): i32
```

### `MaxU32`

```
export gpu MaxU32(a: u32, b: u32): u32
```

### `MemoryUse`

```
export struct MemoryUse
```

Bytes of one kind of memory.

Fields:

- `reserved: int`: What the device holds of the driver.
- `used: int`: The part that live buffers, textures and acceleration structures
  take, at the driver's sizes. The rest is free space in blocks and the
  library's own upload memory.

### `Message`

```
export struct Message
```

One debug-layer or messenger message.

Fields:

- `severity: Severity`
- `id: i64`
- `text: str`

### `Min`

```
export gpu Min(a: f32, b: f32): f32
```

### `MinI32`

```
export gpu MinI32(a: i32, b: i32): i32
```

### `MinU32`

```
export gpu MinU32(a: u32, b: u32): u32
```

### `Missing`

```
export error Missing(feature: Feature)
```

An optional feature was asked for and the adapter lacks it.

### `Misuse`

```
export open enum Misuse
```

The rule a misuse broke. Each value's Format line names the rule.

Variants:

- `StaleHandle`
- `NoPipeline`
- `PipelineKind`
- `GroupMissing`
- `GroupIncompatible`
- `GroupIndex`
- `DynamicOffsetCount`
- `DynamicOffsetAlignment`
- `VertexBufferMissing`
- `IndexBufferMissing`
- `RangeOutOfBounds`
- `BadUsage`
- `AlignmentOffset`
- `AlignmentRowPitch`
- `FormatMismatch`
- `FormatCapability`
- `SamplesMismatch`
- `ExtentMismatch`
- `AttachmentAlsoBound`
- `WriteReadConflict`
- `ShaderMismatch`
- `StageMismatch`
- `BlockTooLarge`
- `UnsignedDxil`
- `MissingSpirv`
- `BadShader`
- `BadLayout`
- `BadView`
- `BadCopyAspect`
- `BindMismatch`
- `LimitExceeded`
- `ImmediatesRange`
- `DebugGroupUnbalanced`
- `ViewFormatNotListed`
- `StorageWriteInRender`
- `TooManyCommands`
- `DebugLayer`
- `NotBuilt`
- `NotUpdatable`
- `GeometryMismatch`
- `BadTransform`
- `StaleTopLevel`
- `NotHeld`
- `AdapterMismatch`
- `ReaderOpen`

### `Mix`

```
export gpu Mix(a: f32, b: f32, t: f32): f32
```

### `NoAdapter`

```
export error NoAdapter
```

No adapter qualifies for the options given.

### `NoBufferUsage`

```
export const NoBufferUsage: BufferUsage = Zero[BufferUsage]()
```

No usage at all.

### `NoFeatures`

```
export const NoFeatures: Features = Zero[Features]()
```

No optional feature.

### `NoPerspective`

```
export struct NoPerspective[T]
```

Fields:

- `val: T`

### `NoTextureUsage`

```
export const NoTextureUsage: TextureUsage = Zero[TextureUsage]()
```

No usage at all.

### `NumWorkgroups`

```
export struct NumWorkgroups
```

Fields:

- `xyz: Vec3u`

### `Open`

```
export Open(heap: &Heap, io: Io, o: DeviceOptions): Error!Device from heap
```

- Flows: The result borrows from heap.
- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes a device by o. Errors: Unsupported (target), NoAdapter,
Missing(feature), DeviceLost, OutOfDeviceMemory, OutOfMemory, Canceled
(only while queued). Runs creation and the format queries through
runtime.Blocking. Allocates the device's tables from heap.

### `OutOfDeviceMemory`

```
export error OutOfDeviceMemory
```

The device's memory is exhausted.

### `PackHalf2x16`

```
export gpu PackHalf2x16(v: Vec2f): u32
```

### `PackSnorm2x16`

```
export gpu PackSnorm2x16(v: Vec2f): u32
```

### `PackSnorm4x8`

```
export gpu PackSnorm4x8(v: Vec4f): u32
```

### `PackUnorm2x16`

```
export gpu PackUnorm2x16(v: Vec2f): u32
```

### `PackUnorm4x8`

```
export gpu PackUnorm4x8(v: Vec4f): u32
```

### `PassDesc`

```
export struct PassDesc
```

The attachments of a render pass; all share one extent.

Fields:

- `colors: []ColorAttachment`
- `depth: ?DepthAttachment`
- `label: str`

### `PiF32`

```
export const PiF32: f32 = 3.14159274
```

### `PipelineLayout`

```
export linear struct PipelineLayout
```

The layout of up to four groups (group i is HLSL space i) and of
immediates bytes (a multiple of 4, at most 128) at b0, space8.

### `PipelineLayout.Close`

```
export PipelineLayout.Close(self, dev: mut Device)
```

Gives the pipeline layout back. O(1).

### `Pow`

```
export gpu Pow(x: f32, y: f32): f32
```

### `Power`

```
export open enum Power
```

Which adapter Open prefers when several qualify.

Variants:

- `Default`
- `HighPerformance`
- `LowPower`

### `PreciseAdd`

```
export gpu PreciseAdd(a: f32, b: f32): f32
```

### `PreciseAdd3`

```
export gpu PreciseAdd3(a: Vec3f, b: Vec3f): Vec3f
```

### `PreciseDiv`

```
export gpu PreciseDiv(a: f32, b: f32): f32
```

### `PreciseDot3`

```
export gpu PreciseDot3(a: Vec3f, b: Vec3f): f32
```

### `PreciseDot4`

```
export gpu PreciseDot4(a: Vec4f, b: Vec4f): f32
```

### `PreciseFma`

```
export gpu PreciseFma(a: f32, b: f32, c: f32): f32
```

### `PreciseMul`

```
export gpu PreciseMul(a: f32, b: f32): f32
```

### `PreciseMul3`

```
export gpu PreciseMul3(a: Vec3f, b: Vec3f): Vec3f
```

### `PreciseSub`

```
export gpu PreciseSub(a: f32, b: f32): f32
```

### `PreciseSub3`

```
export gpu PreciseSub3(a: Vec3f, b: Vec3f): Vec3f
```

### `PresentMode`

```
export open enum PresentMode
```

When a presented frame reaches the screen.

Variants:

- `Fifo`: At vertical blank; never tears; always available.
- `Mailbox`: The newest frame at vertical blank; never tears; Fifo where absent.
- `Immediate`: At once; may tear; Mailbox, then Fifo, where absent.

### `Presented`

```
export struct Presented
```

What a present reported.

Fields:

- `suboptimal: bool`: The surface would present better recreated: Resize when convenient.

### `Radians`

```
export gpu Radians(deg: f32): f32
```

### `RayDesc`

```
export struct RayDesc
```

Fields:

- `origin: Vec3f`
- `t_min: f32`
- `direction: Vec3f`
- `t_max: f32`

### `RayFlagCullBackFacing`

```
export const RayFlagCullBackFacing: u32 = 16
```

### `RayFlagCullFrontFacing`

```
export const RayFlagCullFrontFacing: u32 = 32
```

### `RayFlagCullNoOpaque`

```
export const RayFlagCullNoOpaque: u32 = 128
```

### `RayFlagCullOpaque`

```
export const RayFlagCullOpaque: u32 = 64
```

### `RayFlagNoOpaque`

```
export const RayFlagNoOpaque: u32 = 2
```

### `RayFlagNone`

```
export const RayFlagNone: u32 = 0
```

### `RayFlagOpaque`

```
export const RayFlagOpaque: u32 = 1
```

### `RayFlagSkipClosestHit`

```
export const RayFlagSkipClosestHit: u32 = 8
```

### `RayFlagTerminateOnFirstHit`

```
export const RayFlagTerminateOnFirstHit: u32 = 4
```

### `RayHit`

```
export struct RayHit
```

Result of a committed triangle ray query intersection.

Fields:

- `found: bool`
- `instance: u32`: User-assigned custom instance ID (`TopLevelInstance.custom_id` /
  HLSL `CommittedInstanceID()`).
- `instance_index: u32`: Zero-based instance index in the top-level acceleration structure
  (HLSL `CommittedInstanceIndex()`).
- `geometry: u32`: Geometry index within the hit bottom-level acceleration structure.
- `primitive: u32`: Triangle primitive index within the hit geometry.
- `t: f32`: Hit distance along the ray direction.
- `barycentrics: Vec2f`: Barycentric weights of the second and third triangle corners.
- `front_face: bool`: True when the ray hit the triangle's front face.
- `object_to_world: Mat3x4f`: 3x4 row-major object-to-world instance transform.
- `world_to_object: Mat3x4f`: 3x4 row-major world-to-object instance transform.

### `RayQuery`

```
export struct RayQuery
```

Low-level inline ray query state for custom candidate / alpha-test loops.

### `RayQuery.CandidateBarycentrics`

```
export gpu RayQuery.CandidateBarycentrics(&self): Vec2f
```

### `RayQuery.CandidateFrontFace`

```
export gpu RayQuery.CandidateFrontFace(&self): bool
```

### `RayQuery.CandidateGeometry`

```
export gpu RayQuery.CandidateGeometry(&self): u32
```

### `RayQuery.CandidateHit`

```
export gpu RayQuery.CandidateHit(&self): bool
```

### `RayQuery.CandidateInstance`

```
export gpu RayQuery.CandidateInstance(&self): u32
```

### `RayQuery.CandidateInstanceIndex`

```
export gpu RayQuery.CandidateInstanceIndex(&self): u32
```

### `RayQuery.CandidateObjectToWorld`

```
export gpu RayQuery.CandidateObjectToWorld(&self): Mat3x4f
```

### `RayQuery.CandidatePrimitive`

```
export gpu RayQuery.CandidatePrimitive(&self): u32
```

### `RayQuery.CandidateT`

```
export gpu RayQuery.CandidateT(&self): f32
```

### `RayQuery.CandidateWorldToObject`

```
export gpu RayQuery.CandidateWorldToObject(&self): Mat3x4f
```

### `RayQuery.Committed`

```
export gpu RayQuery.Committed(&self): RayHit
```

### `RayQuery.ConfirmTriangle`

```
export gpu RayQuery.ConfirmTriangle(mut self)
```

### `RayQuery.Proceed`

```
export gpu RayQuery.Proceed(mut self): bool
```

### `RayQuery.Terminate`

```
export gpu RayQuery.Terminate(mut self)
```

### `RayQuery.TraceInline`

```
export gpu RayQuery.TraceInline[const G: int, const B: int](
    accel: AccelStruct[G, B],
    flags: u32,
    mask: u32,
    ray: RayDesc,
): RayQuery
```

### `RenderPass`

```
export linear view struct RenderPass
```

A render pass being recorded. Linear: End it.

### `RenderPass.Draw`

```
export RenderPass.Draw(
    mut self,
    vertices: int,
    instances: int,
    first_vertex: int,
    first_instance: int,
)
```

Draws vertices. SV_VertexID excludes first_vertex and SV_InstanceID
excludes first_instance on both backends, as on D3D12. O(1); see the per-draw budget.

### `RenderPass.DrawIndexed`

```
export RenderPass.DrawIndexed(
    mut self,
    indices: int,
    instances: int,
    first_index: int,
    base_vertex: int,
    first_instance: int,
)
```

Draws indexed vertices; first_index + indices must fit the index buffer.

### `RenderPass.DrawIndexedIndirect`

```
export RenderPass.DrawIndexedIndirect(mut self, args: &Buffer, offset: int)
```

Draws indexed vertices using a 20-byte `DrawIndexedIndirectArgs` record
stored in `args` at `offset` (4-byte aligned). `args` must have
`BufferUsage.indirect`. O(1).

### `RenderPass.DrawIndirect`

```
export RenderPass.DrawIndirect(mut self, args: &Buffer, offset: int)
```

Draws vertices using a 16-byte `DrawIndirectArgs` record stored in `args`
at `offset` (4-byte aligned). `args` must have `BufferUsage.indirect`. O(1).

### `RenderPass.End`

```
export RenderPass.End(self)
```

Ends the pass. O(1).

### `RenderPass.PopDebugGroup`

```
export RenderPass.PopDebugGroup(mut self)
```

Closes the innermost debug group. O(1).

### `RenderPass.PushDebugGroup`

```
export RenderPass.PushDebugGroup(mut self, label: str)
```

Opens a debug group. O(label).

### `RenderPass.SetBindGroup`

```
export RenderPass.SetBindGroup(mut self, index: int, g: &BindGroup, dynamic: []u32)
```

Binds group g at index; dynamic holds one offset per dynamic entry, in
binding order. O(dynamic).

### `RenderPass.SetBlendConstant`

```
export RenderPass.SetBlendConstant(mut self, r: f32, g: f32, b: f32, a: f32)
```

Sets the blend constant. O(1).

### `RenderPass.SetImmediateTyped`

```
export RenderPass.SetImmediateTyped[T: Plain](mut self, v: &T)
```

Uploads a plain zero-padded immediate struct at offset 0 of a render pass.

### `RenderPass.SetImmediates`

```
export RenderPass.SetImmediates(mut self, offset: int, data: []u8)
```

Sets immediates bytes at offset (multiples of 4). O(bytes).

### `RenderPass.SetIndexBuffer`

```
export RenderPass.SetIndexBuffer(mut self, b: &Buffer, format: IndexFormat, offset: int)
```

Binds the index buffer. O(1).

### `RenderPass.SetPipeline`

```
export RenderPass.SetPipeline(mut self, p: &RenderPipeline)
```

Binds a pipeline; bindings and immediates of an incompatible layout
become unbound. O(1).

### `RenderPass.SetScissor`

```
export RenderPass.SetScissor(mut self, x: int, y: int, w: int, h: int)
```

Sets the scissor rectangle, clamped to the attachments. O(1).

### `RenderPass.SetStencilReference`

```
export RenderPass.SetStencilReference(mut self, value: u32)
```

Sets the stencil reference. O(1).

### `RenderPass.SetVertexBuffer`

```
export RenderPass.SetVertexBuffer(mut self, slot: int, b: &Buffer, offset: int)
```

Binds a vertex buffer slot from offset to the buffer's end. O(1).

### `RenderPass.SetViewport`

```
export RenderPass.SetViewport(
    mut self,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    min_depth: f32,
    max_depth: f32,
)
```

Sets the viewport, in framebuffer pixels with Y down. O(1).

### `RenderPipeline`

```
export linear struct RenderPipeline
```

A compiled render pipeline.

### `RenderPipeline.Close`

```
export RenderPipeline.Close(self, dev: mut Device)
```

Gives the pipeline back. O(1).

### `RenderPipelineDesc`

```
export struct RenderPipelineDesc
```

Everything a render pipeline fixes besides its shaders and layout.
Start from DefaultRenderPipeline and assign the fields you change.

Fields:

- `vertex_layouts: []VertexLayout`
- `topology: Topology`
- `strip_index_format: ?IndexFormat`: For strip topologies with indexed draws: the index format whose
  all-ones value restarts the strip.
- `cull: Cull`
- `front: FrontFace`
- `targets: []ColorTarget`
- `depth: ?DepthStencil`
- `samples: int`
- `alpha_to_coverage: bool`
- `label: str`

### `ReverseBits`

```
export gpu ReverseBits(x: u32): u32
```

### `Round`

```
export gpu Round(x: f32): f32
```

Nearest integer with halfway cases rounded away from zero.

### `RoundEven`

```
export gpu RoundEven(x: f32): f32
```

### `SampleIndex`

```
export struct SampleIndex
```

Fields:

- `value: u32`

### `SampleType`

```
export open enum SampleType
```

What a sampled texture binding returns.

Variants:

- `Float`
- `UnfilterableFloat`
- `Depth`
- `Sint`
- `Uint`

### `Sampler`

```
export linear struct Sampler
```

A sampler its device owns.

### `Sampler.Close`

```
export Sampler.Close(self, dev: mut Device)
```

Gives the sampler back. O(1).

### `SamplerBind`

```
export struct SamplerBind[const G: int, const B: int]
```

### `SamplerDesc`

```
export struct SamplerDesc
```

How a sampler filters and addresses. Start from DefaultSamplerDesc.

Fields:

- `min: Filter`
- `mag: Filter`
- `mip: Filter`
- `address_u: Address`
- `address_v: Address`
- `address_w: Address`
- `lod_min: f32`
- `lod_max: f32`
- `anisotropy: int`: 1 to 16; above 1 needs every filter Linear and sampler_anisotropy.
- `compare: ?Compare`: some: a comparison sampler for shadow maps.

### `Saturate`

```
export gpu Saturate(x: f32): f32
```

### `ScalarAddVec2f`

```
export gpu ScalarAddVec2f(s: f32, v: Vec2f): Vec2f
```

### `ScalarAddVec3f`

```
export gpu ScalarAddVec3f(s: f32, v: Vec3f): Vec3f
```

### `ScalarAddVec4f`

```
export gpu ScalarAddVec4f(s: f32, v: Vec4f): Vec4f
```

### `ScalarDivVec2f`

```
export gpu ScalarDivVec2f(s: f32, v: Vec2f): Vec2f
```

### `ScalarDivVec3f`

```
export gpu ScalarDivVec3f(s: f32, v: Vec3f): Vec3f
```

### `ScalarDivVec4f`

```
export gpu ScalarDivVec4f(s: f32, v: Vec4f): Vec4f
```

### `ScalarMulVec2f`

```
export gpu ScalarMulVec2f(s: f32, v: Vec2f): Vec2f
```

### `ScalarMulVec3f`

```
export gpu ScalarMulVec3f(s: f32, v: Vec3f): Vec3f
```

### `ScalarMulVec4f`

```
export gpu ScalarMulVec4f(s: f32, v: Vec4f): Vec4f
```

### `ScalarSubVec2f`

```
export gpu ScalarSubVec2f(s: f32, v: Vec2f): Vec2f
```

### `ScalarSubVec3f`

```
export gpu ScalarSubVec3f(s: f32, v: Vec3f): Vec3f
```

### `ScalarSubVec4f`

```
export gpu ScalarSubVec4f(s: f32, v: Vec4f): Vec4f
```

### `SelectF32`

```
export gpu SelectF32(cond: bool, a: f32, b: f32): f32
```

### `SelectI32`

```
export gpu SelectI32(cond: bool, a: i32, b: i32): i32
```

### `SelectU32`

```
export gpu SelectU32(cond: bool, a: u32, b: u32): u32
```

### `SelectVec2f`

```
export gpu SelectVec2f(cond: Vec2b, a: Vec2f, b: Vec2f): Vec2f
```

### `SelectVec2i`

```
export gpu SelectVec2i(cond: Vec2b, a: Vec2i, b: Vec2i): Vec2i
```

### `SelectVec2u`

```
export gpu SelectVec2u(cond: Vec2b, a: Vec2u, b: Vec2u): Vec2u
```

### `SelectVec3f`

```
export gpu SelectVec3f(cond: Vec3b, a: Vec3f, b: Vec3f): Vec3f
```

### `SelectVec3i`

```
export gpu SelectVec3i(cond: Vec3b, a: Vec3i, b: Vec3i): Vec3i
```

### `SelectVec3u`

```
export gpu SelectVec3u(cond: Vec3b, a: Vec3u, b: Vec3u): Vec3u
```

### `SelectVec4f`

```
export gpu SelectVec4f(cond: Vec4b, a: Vec4f, b: Vec4f): Vec4f
```

### `SelectVec4i`

```
export gpu SelectVec4i(cond: Vec4b, a: Vec4i, b: Vec4i): Vec4i
```

### `SelectVec4u`

```
export gpu SelectVec4u(cond: Vec4b, a: Vec4u, b: Vec4u): Vec4u
```

### `Severity`

```
export open enum Severity
```

How bad a Message is.

Variants:

- `Info`
- `Warning`
- `Error`

### `Shader`

```
export linear struct Shader
```

A checked shader module.

### `Shader.Close`

```
export Shader.Close(self, dev: mut Device)
```

Gives the shader back. O(1).

### `ShaderBindSampler`

```
export const ShaderBindSampler: u8 = 4
```

### `ShaderBindStorage`

```
export const ShaderBindStorage: u8 = 2
```

### `ShaderBindStorageTexture`

```
export const ShaderBindStorageTexture: u8 = 6
```

### `ShaderBindTexture`

```
export const ShaderBindTexture: u8 = 3
```

### `ShaderBindTopLevel`

```
export const ShaderBindTopLevel: u8 = 5
```

### `ShaderBindUniform`

```
export const ShaderBindUniform: u8 = 1
```

### `ShaderBindingInfo`

```
export struct ShaderBindingInfo
```

One reflected resource binding of a compiled Mk shader.

Fields:

- `group: u32`
- `binding: u32`
- `kind: u8`
- `read_only: bool`
- `dynamic: bool`
- `comparison: bool`
- `multisampled: bool`
- `min_size: u32`
- `stride: u32`
- `sample_type: SampleType`
- `dimension: ViewDimension`
- `storage_format: TextureFormat`

### `ShaderBindingInfo.ToLayoutEntry`

```
export ShaderBindingInfo.ToLayoutEntry(&self, vis: Visibility): LayoutEntry
```

Converts this reflected shader binding into a `LayoutEntry` with stage
visibility `vis`. O(1).

### `ShaderCode`

```
export struct ShaderCode
```

One logical shader. spirv is always required: it is the interface the
library checks for both backends. dxil is required on D3D12 and must
come from the same source and compiler run.

Fields:

- `spirv: []u8`
- `dxil: []u8`

### `ShaderOf`

```
export ShaderOf[F](entry: F): CompiledShader
```

Compiles a `shader compute`, `shader vertex`, or `shader fragment` entry
point (including const-generic instantiations) into a static CompiledShader
containing verified SPIR-V 1.6 and DXIL bytecode plus reflection metadata.

### `ShaderVertexInputInfo`

```
export struct ShaderVertexInputInfo
```

One reflected vertex attribute input of a compiled Mk vertex shader.

Fields:

- `location: u32`
- `slot: u32`
- `format: VertexFormat`
- `offset: u32`

### `SharedContent`

```
export struct SharedContent
```

One content a reader holds: the index of its buffer, and its number as
Publish returned it.

Fields:

- `index: int`
- `number: u64`

### `SharedKey`

```
export linear struct SharedKey
```

The way into a shared buffer for the task that reads it. It goes to
another task by value, opens a reader as often as one is needed, one at a
time, and keeps the memory alive while it exists. Linear: end it with
Close.

### `SharedKey.Close`

```
export SharedKey.Close(self)
```

Ends the key: no reader can be opened any more. One that is open stays.
O(1).

### `SharedReader`

```
export linear struct SharedReader
```

The end of a shared buffer that reads it. Linear: end it with Close.

### `SharedReader.Buffer`

```
export SharedReader.Buffer(&self, i: int): &Buffer from self
```

- Flows: The result borrows from self.

Buffer i of the three, 0 to SharedTurns - 1, for bind groups and
commands. Only the one Latest names can be used, and the others are a
misuse (NotHeld). O(1).

### `SharedReader.Close`

```
export SharedReader.Close(self, dev: mut Device)
```

Ends the reader. Its buffers go back to the writer when this device's GPU
is done with them, at once if dev is lost, and the newest content stays for
the next reader. Panics (code 12) given another device. O(1).

### `SharedReader.Latest`

```
export SharedReader.Latest(mut self, dev: mut Device): Error!?SharedContent
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

The newest finished content, or none before the first. The reader has it
until a later Latest names another index. Never waits: while this device's
GPU still uses the content before the current one, the answer stays the
current one. dev is the device that opened the reader; any other is
Invalid(StaleHandle). Errors: also DeviceLost, OutOfMemory. O(1).

### `SharedTurns`

```
export const SharedTurns: int = 3
```

How many buffers of a shared buffer take turns: their indices are 0 to
SharedTurns - 1.

### `SharedWriter`

```
export linear struct SharedWriter
```

The end of a shared buffer that fills it. Linear: end it with Close.

### `SharedWriter.Buffer`

```
export SharedWriter.Buffer(&self, i: int): &Buffer from self
```

- Flows: The result borrows from self.

Buffer i of the three, 0 to SharedTurns - 1, for bind groups and
commands. Only the one Target names can be used, and the others are a
misuse (NotHeld). O(1).

### `SharedWriter.Close`

```
export SharedWriter.Close(self, dev: mut Device)
```

Ends the writer. What was published stays for the reader, also when dev is
lost or closed next. Panics (code 12) given another device. O(1).

### `SharedWriter.Publish`

```
export SharedWriter.Publish(mut self, io: Io, dev: mut Device): Error!u64
```

- Errors: Error (Canceled, OutOfMemory, DeviceLost(reason: LossReason), Driver(code: i64, call: Call), Invalid(misuse: Misuse, at: int), Missing(feature: Feature), NoAdapter, OutOfDeviceMemory, SurfaceLost, Unsupported)

Makes the target the newest content and returns its number: 1 for the
first, and one more each time. First waits until this device's GPU has
finished every submission, so a reader can never see an unfinished
content, and its GPU never waits for this one. The reader is not waited
for either.

Errors: Invalid(BadUsage) without a target, Invalid(StaleHandle) for
another device, DeviceLost, Canceled (repeatable). After an error the
reader keeps what was published before. Suspends.

### `SharedWriter.Target`

```
export SharedWriter.Target(mut self, dev: mut Device): Invalid!int
```

- Errors: Invalid(misuse: Misuse, at: int)

The index of the buffer to fill with the next content, the same until
Publish. Its bytes are left over from an earlier content or zero, so
write all that a reader may look at. Never waits: with no free buffer it
takes back the last content, if the reader has not taken it, and the
reader then goes on with what it has until the next one. Ask when there is
something to write. dev is the device that made the shared buffer; any
other is Invalid(StaleHandle). O(1).

### `Sign`

```
export gpu Sign(x: f32): f32
```

### `Sin`

```
export gpu Sin(x: f32): f32
```

### `Sinh`

```
export gpu Sinh(x: f32): f32
```

### `Sint8x2`

```
export struct Sint8x2
```

Fields:

- `x: i8`
- `y: i8`

### `Sint8x4`

```
export struct Sint8x4
```

Fields:

- `x: i8`
- `y: i8`
- `z: i8`
- `w: i8`

### `SliceBytes`

```
export SliceBytes[T: Plain](xs: []T): []u8 from xs
```

- Flows: The result borrows from xs.

Reinterprets a slice of plain, zero-padded elements as raw bytes for GPU
upload. Checked at compile time: element types with padding are E1302.

### `SliceBytesMut`

```
export SliceBytesMut[T: Plain](xs: mut []T): mut []u8 from xs
```

- Flows: The result borrows from xs.

Reinterprets a mutable slice of plain, zero-padded elements as mutable raw
bytes for GPU readback. Checked at compile time: element types with padding
are E1302.

### `SmoothStep`

```
export gpu SmoothStep(edge0: f32, edge1: f32, x: f32): f32
```

### `Snorm16x2`

```
export struct Snorm16x2
```

Fields:

- `r: i16`
- `g: i16`

### `Snorm16x4`

```
export struct Snorm16x4
```

Fields:

- `r: i16`
- `g: i16`
- `b: i16`
- `a: i16`

### `Snorm8x2`

```
export struct Snorm8x2
```

Fields:

- `r: i8`
- `g: i8`

### `Snorm8x4`

```
export struct Snorm8x4
```

Fields:

- `r: i8`
- `g: i8`
- `b: i8`
- `a: i8`

### `Sqrt`

```
export gpu Sqrt(x: f32): f32
```

### `Stage`

```
export open enum Stage
```

A shader stage.

Variants:

- `Vertex`
- `Fragment`
- `Compute`

### `Stencil`

```
export struct Stencil
```

Stencil state: two faces, one read mask and one write mask for both
(D3D12 has one pair).

Fields:

- `front: StencilFace`
- `back: StencilFace`
- `read_mask: u8`
- `write_mask: u8`

### `StencilFace`

```
export struct StencilFace
```

Stencil state of one face.

Fields:

- `compare: Compare`
- `on_fail: StencilOp`
- `on_depth_fail: StencilOp`
- `on_pass: StencilOp`

### `StencilOp`

```
export open enum StencilOp
```

A stencil operation.

Variants:

- `Keep`
- `Zero`
- `Replace`
- `IncrementClamp`
- `DecrementClamp`
- `Invert`
- `IncrementWrap`
- `DecrementWrap`

### `Step`

```
export gpu Step(edge: f32, x: f32): f32
```

### `StepMode`

```
export open enum StepMode
```

How a vertex buffer steps.

Variants:

- `Vertex`
- `Instance`

### `Storage`

```
export struct Storage[const G: int, const B: int, T: Plain]
```

### `Storage.Get`

```
export gpu Storage[G, B, T].Get(&self, idx: u32): T
```

- Flows: The result borrows what self refers to; self is free after the call.

### `Storage.Len`

```
export gpu Storage[G, B, T].Len(&self): u32
```

### `StorageMut`

```
export struct StorageMut[const G: int, const B: int, T: Plain]
```

### `StorageMut.AtomicAdd`

```
export gpu StorageMut[G, B, T].AtomicAdd(self, idx: u32, val: T): T
```

- Flows: The result borrows from self and val.

### `StorageMut.AtomicAnd`

```
export gpu StorageMut[G, B, T].AtomicAnd(self, idx: u32, val: T): T
```

- Flows: The result borrows from self and val.

### `StorageMut.AtomicCompareExchange`

```
export gpu StorageMut[G, B, T].AtomicCompareExchange(self, idx: u32, cmp: T, val: T): T
```

- Flows: The result borrows from self, cmp and val.

### `StorageMut.AtomicExchange`

```
export gpu StorageMut[G, B, T].AtomicExchange(self, idx: u32, val: T): T
```

- Flows: The result borrows from self and val.

### `StorageMut.AtomicMax`

```
export gpu StorageMut[G, B, T].AtomicMax(self, idx: u32, val: T): T
```

- Flows: The result borrows from self and val.

### `StorageMut.AtomicMin`

```
export gpu StorageMut[G, B, T].AtomicMin(self, idx: u32, val: T): T
```

- Flows: The result borrows from self and val.

### `StorageMut.AtomicOr`

```
export gpu StorageMut[G, B, T].AtomicOr(self, idx: u32, val: T): T
```

- Flows: The result borrows from self and val.

### `StorageMut.AtomicSub`

```
export gpu StorageMut[G, B, T].AtomicSub(self, idx: u32, val: T): T
```

- Flows: The result borrows from self and val.

### `StorageMut.AtomicXor`

```
export gpu StorageMut[G, B, T].AtomicXor(self, idx: u32, val: T): T
```

- Flows: The result borrows from self and val.

### `StorageMut.Get`

```
export gpu StorageMut[G, B, T].Get(&self, idx: u32): T
```

- Flows: The result borrows what self refers to; self is free after the call.

### `StorageMut.Len`

```
export gpu StorageMut[G, B, T].Len(&self): u32
```

### `StorageMut.Set`

```
export gpu StorageMut[G, B, T].Set(self, idx: u32, val: T)
```

### `StorageTex2D`

```
export struct StorageTex2D[const G: int, const B: int, Fmt]
```

### `StorageTex2D.Dimensions`

```
export gpu StorageTex2D[G, B, Fmt].Dimensions(self): Vec2u
```

### `StorageTex2D.Load`

```
export gpu StorageTex2D[G, B, Fmt].Load(self, coord: Vec2i): Vec4f
```

### `StorageTex2D.LoadI32`

```
export gpu StorageTex2D[G, B, Fmt].LoadI32(self, coord: Vec2i): Vec4i
```

### `StorageTex2D.LoadU32`

```
export gpu StorageTex2D[G, B, Fmt].LoadU32(self, coord: Vec2i): Vec4u
```

### `StorageTex2DArray`

```
export struct StorageTex2DArray[const G: int, const B: int, Fmt]
```

### `StorageTex2DArray.Dimensions`

```
export gpu StorageTex2DArray[G, B, Fmt].Dimensions(self): Vec3u
```

### `StorageTex2DArray.Load`

```
export gpu StorageTex2DArray[G, B, Fmt].Load(self, coord: Vec2i, layer: i32): Vec4f
```

### `StorageTex2DArrayMut`

```
export struct StorageTex2DArrayMut[const G: int, const B: int, Fmt]
```

### `StorageTex2DArrayMut.Dimensions`

```
export gpu StorageTex2DArrayMut[G, B, Fmt].Dimensions(self): Vec3u
```

### `StorageTex2DArrayMut.Load`

```
export gpu StorageTex2DArrayMut[G, B, Fmt].Load(self, coord: Vec2i, layer: i32): Vec4f
```

### `StorageTex2DArrayMut.Store`

```
export gpu StorageTex2DArrayMut[G, B, Fmt].Store(self, coord: Vec2i, layer: i32, val: Vec4f)
```

### `StorageTex2DMut`

```
export struct StorageTex2DMut[const G: int, const B: int, Fmt]
```

### `StorageTex2DMut.Dimensions`

```
export gpu StorageTex2DMut[G, B, Fmt].Dimensions(self): Vec2u
```

### `StorageTex2DMut.Load`

```
export gpu StorageTex2DMut[G, B, Fmt].Load(self, coord: Vec2i): Vec4f
```

### `StorageTex2DMut.LoadI32`

```
export gpu StorageTex2DMut[G, B, Fmt].LoadI32(self, coord: Vec2i): Vec4i
```

### `StorageTex2DMut.LoadU32`

```
export gpu StorageTex2DMut[G, B, Fmt].LoadU32(self, coord: Vec2i): Vec4u
```

### `StorageTex2DMut.Store`

```
export gpu StorageTex2DMut[G, B, Fmt].Store(self, coord: Vec2i, val: Vec4f)
```

### `StorageTex2DMut.StoreI32`

```
export gpu StorageTex2DMut[G, B, Fmt].StoreI32(self, coord: Vec2i, val: Vec4i)
```

### `StorageTex2DMut.StoreU32`

```
export gpu StorageTex2DMut[G, B, Fmt].StoreU32(self, coord: Vec2i, val: Vec4u)
```

### `StorageTex3D`

```
export struct StorageTex3D[const G: int, const B: int, Fmt]
```

### `StorageTex3D.Dimensions`

```
export gpu StorageTex3D[G, B, Fmt].Dimensions(self): Vec3u
```

### `StorageTex3D.Load`

```
export gpu StorageTex3D[G, B, Fmt].Load(self, coord: Vec3i): Vec4f
```

### `StorageTex3DMut`

```
export struct StorageTex3DMut[const G: int, const B: int, Fmt]
```

### `StorageTex3DMut.Dimensions`

```
export gpu StorageTex3DMut[G, B, Fmt].Dimensions(self): Vec3u
```

### `StorageTex3DMut.Load`

```
export gpu StorageTex3DMut[G, B, Fmt].Load(self, coord: Vec3i): Vec4f
```

### `StorageTex3DMut.Store`

```
export gpu StorageTex3DMut[G, B, Fmt].Store(self, coord: Vec3i, val: Vec4f)
```

### `Store`

```
export enum Store
```

What an attachment keeps when the pass ends.

Variants:

- `Store`
- `Discard`

### `SubgroupOpArithmetic`

```
export const SubgroupOpArithmetic: u32 = 1 << 2
```

### `SubgroupOpBallot`

```
export const SubgroupOpBallot: u32 = 1 << 3
```

### `SubgroupOpBasic`

```
export const SubgroupOpBasic: u32 = 1 << 0
```

### `SubgroupOpClustered`

```
export const SubgroupOpClustered: u32 = 1 << 6
```

### `SubgroupOpQuad`

```
export const SubgroupOpQuad: u32 = 1 << 7
```

### `SubgroupOpShuffle`

```
export const SubgroupOpShuffle: u32 = 1 << 4
```

### `SubgroupOpShuffleRelative`

```
export const SubgroupOpShuffleRelative: u32 = 1 << 5
```

### `SubgroupOpVote`

```
export const SubgroupOpVote: u32 = 1 << 1
```

### `SurfaceLost`

```
export error SurfaceLost
```

The window under a swapchain is gone.

### `SurfaceTexture`

```
export linear view struct SurfaceTexture
```

One image of a swapchain to render into and present. Holds the swapchain
exclusively. Linear: Present it, or Abandon it.

### `SurfaceTexture.Abandon`

```
export SurfaceTexture.Abandon(self)
```

Gives the image back unpresented. The next Acquire answers Outdated and
Resize recreates the swapchain. Never fails; needs no device. O(1).

### `SurfaceTexture.View`

```
export SurfaceTexture.View(&self): &TextureView from self
```

- Flows: The result borrows from self.

The image's render-target view, valid while t lives. O(1).

### `Swapchain`

```
export linear struct Swapchain
```

The images a window shows. Linear: end it with Close.

### `Swapchain.Close`

```
export Swapchain.Close(self, io: Io, dev: mut Device)
```

Waits until the GPU and the presentation engine are done with the
images, then releases them. The window may be closed before or after,
and dev only after. Not cancellable; never fails.

### `SwapchainInfo`

```
export struct SwapchainInfo
```

What a swapchain was granted.

Fields:

- `format: TextureFormat`
- `mode: PresentMode`
- `width: int`
- `height: int`
- `images: int`: Images the driver made; may exceed SwapchainOptions.buffers.

### `SwapchainOptions`

```
export struct SwapchainOptions
```

How NewSwapchain configures the surface. format is one of Bgra8Unorm,
Bgra8UnormSrgb, Rgba8Unorm, Rgba8UnormSrgb. Start from
DefaultSwapchainOptions.

Fields:

- `format: TextureFormat`
- `mode: PresentMode`
- `buffers: int`: Back buffers asked for: 2 or 3.
- `copy_src: bool`: Also copy_src, where the surface allows it (screenshots).

### `Tan`

```
export gpu Tan(x: f32): f32
```

### `Tanh`

```
export gpu Tanh(x: f32): f32
```

### `Texture`

```
export linear struct Texture
```

A texture its device owns. Linear: end it with Close.

### `Texture.Close`

```
export Texture.Close(self, dev: mut Device)
```

Gives the texture back, as Buffer.Close. O(1).

### `Texture2D`

```
export struct Texture2D[const G: int, const B: int, T]
```

### `Texture2D.Dimensions`

```
export gpu Texture2D[G, B, T].Dimensions(self): Vec2u
```

### `Texture2D.Load`

```
export gpu Texture2D[G, B, T].Load(self, coord: Vec2i, mip: i32): Vec4f
```

### `Texture2D.LoadI32`

```
export gpu Texture2D[G, B, T].LoadI32(self, coord: Vec2i, mip: i32): Vec4i
```

### `Texture2D.LoadU32`

```
export gpu Texture2D[G, B, T].LoadU32(self, coord: Vec2i, mip: i32): Vec4u
```

### `Texture2D.Sample`

```
export gpu Texture2D[G, B, T].Sample[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
): Vec4f
```

### `Texture2D.SampleBias`

```
export gpu Texture2D[G, B, T].SampleBias[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    bias: f32,
): Vec4f
```

### `Texture2D.SampleGrad`

```
export gpu Texture2D[G, B, T].SampleGrad[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    ddx: Vec2f,
    ddy: Vec2f,
): Vec4f
```

### `Texture2D.SampleLevel`

```
export gpu Texture2D[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    lod: f32,
): Vec4f
```

### `Texture2DArray`

```
export struct Texture2DArray[const G: int, const B: int, T]
```

### `Texture2DArray.Dimensions`

```
export gpu Texture2DArray[G, B, T].Dimensions(self): Vec3u
```

### `Texture2DArray.Load`

```
export gpu Texture2DArray[G, B, T].Load(self, coord: Vec2i, layer: i32, mip: i32): Vec4f
```

### `Texture2DArray.LoadI32`

```
export gpu Texture2DArray[G, B, T].LoadI32(self, coord: Vec2i, layer: i32, mip: i32): Vec4i
```

### `Texture2DArray.LoadU32`

```
export gpu Texture2DArray[G, B, T].LoadU32(self, coord: Vec2i, layer: i32, mip: i32): Vec4u
```

### `Texture2DArray.Sample`

```
export gpu Texture2DArray[G, B, T].Sample[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    layer: u32,
): Vec4f
```

### `Texture2DArray.SampleLevel`

```
export gpu Texture2DArray[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    uv: Vec2f,
    layer: u32,
    lod: f32,
): Vec4f
```

### `Texture2DMS`

```
export struct Texture2DMS[const G: int, const B: int, T]
```

### `Texture2DMS.Load`

```
export gpu Texture2DMS[G, B, T].Load(self, coord: Vec2i, sample: i32): Vec4f
```

### `Texture3D`

```
export struct Texture3D[const G: int, const B: int, T]
```

### `Texture3D.Dimensions`

```
export gpu Texture3D[G, B, T].Dimensions(self): Vec3u
```

### `Texture3D.Load`

```
export gpu Texture3D[G, B, T].Load(self, coord: Vec3i, mip: i32): Vec4f
```

### `Texture3D.LoadI32`

```
export gpu Texture3D[G, B, T].LoadI32(self, coord: Vec3i, mip: i32): Vec4i
```

### `Texture3D.LoadU32`

```
export gpu Texture3D[G, B, T].LoadU32(self, coord: Vec3i, mip: i32): Vec4u
```

### `Texture3D.Sample`

```
export gpu Texture3D[G, B, T].Sample[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    uvw: Vec3f,
): Vec4f
```

### `Texture3D.SampleLevel`

```
export gpu Texture3D[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    uvw: Vec3f,
    lod: f32,
): Vec4f
```

### `TextureCube`

```
export struct TextureCube[const G: int, const B: int, T]
```

### `TextureCube.Sample`

```
export gpu TextureCube[G, B, T].Sample[const SG: int, const SB: int](
    self,
    ctx: FragmentCtx,
    smp: SamplerBind[SG, SB],
    dir: Vec3f,
): Vec4f
```

### `TextureCube.SampleLevel`

```
export gpu TextureCube[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    dir: Vec3f,
    lod: f32,
): Vec4f
```

### `TextureCubeArray`

```
export struct TextureCubeArray[const G: int, const B: int, T]
```

### `TextureCubeArray.SampleLevel`

```
export gpu TextureCubeArray[G, B, T].SampleLevel[const SG: int, const SB: int](
    self,
    smp: SamplerBind[SG, SB],
    dir: Vec3f,
    layer: u32,
    lod: f32,
): Vec4f
```

### `TextureDesc`

```
export struct TextureDesc
```

A two-dimensional texture, an array of them, a cube, or a 3D volume (when
depth > 1). Start from DefaultTextureDesc.

Fields:

- `format: TextureFormat`
- `width: int`
- `height: int`
- `layers: int`: Layers: 1, or 6 and more for a cube (width == height). Must be 1 when depth > 1.
- `mips: int`
- `samples: int`: 1 or 4.
- `usage: TextureUsage`
- `view_formats: []TextureFormat`: Other formats views of it may take (sRGB or linear twins only).
- `label: str`
- `depth: int`: Depth: 0 or 1 for 2D/array/cube textures; > 1 creates a 3D volume texture.

### `TextureFormat`

```
export open enum TextureFormat
```

The texel formats. Depth24PlusStencil8 is D24S8 where the device has it
and D32S8 where it does not; its depth aspect cannot be copied.

Variants:

- `R8Unorm`
- `R8Snorm`
- `R8Uint`
- `R8Sint`
- `Rg8Unorm`
- `Rg8Snorm`
- `Rg8Uint`
- `Rg8Sint`
- `Rgba8Unorm`
- `Rgba8UnormSrgb`
- `Rgba8Snorm`
- `Rgba8Uint`
- `Rgba8Sint`
- `Bgra8Unorm`
- `Bgra8UnormSrgb`
- `Rgb10a2Unorm`
- `Rg11b10Ufloat`
- `R16Float`
- `Rg16Float`
- `Rgba16Float`
- `R16Uint`
- `R16Sint`
- `Rgba16Uint`
- `Rgba16Sint`
- `R32Float`
- `Rg32Float`
- `Rgba32Float`
- `R32Uint`
- `R32Sint`
- `Rg32Uint`
- `Rgba32Uint`
- `Depth16Unorm`
- `Depth32Float`
- `Depth24PlusStencil8`
- `Depth32FloatStencil8`
- `Bc1Unorm`
- `Bc1UnormSrgb`
- `Bc3Unorm`
- `Bc3UnormSrgb`
- `Bc4Unorm`
- `Bc5Unorm`
- `Bc6hUfloat`
- `Bc7Unorm`
- `Bc7UnormSrgb`

### `TextureRegion`

```
export struct TextureRegion
```

One mip of a range of layers of a texture, from an origin.

Fields:

- `texture: &Texture`
- `mip: int`
- `layer: int`
- `x: int`
- `y: int`
- `aspect: Aspect`

### `TextureUsage`

```
export struct TextureUsage
```

What a texture may be used for. Start from NoTextureUsage.

Fields:

- `copy_src: bool`
- `copy_dst: bool`
- `sampled: bool`
- `render_target: bool`
- `storage: bool`: Bound to a StorageTexture entry (read-only or writable image load/store).

### `TextureView`

```
export linear struct TextureView
```

A view of a texture. The texture lives while the view does.

### `TextureView.Close`

```
export TextureView.Close(self, dev: mut Device)
```

Gives the view back. O(1).

### `TopLevel`

```
export linear struct TopLevel
```

Instances of bottom levels: what a shader traces. Linear: end it with Close.

### `TopLevel.Close`

```
export TopLevel.Close(self, dev: mut Device)
```

Gives the top level back; its memory goes when the GPU and every bind
group are done with it, and with it its hold on its bottom levels. Panics
(code 12) given another device. O(1); a top level the GPU is done with
goes at once, in O(its bottom levels).

### `TopLevelDesc`

```
export struct TopLevelDesc
```

The largest build a top level must hold. Start from DefaultTopLevelDesc.

Fields:

- `max_instances: int`: 1 to 16,777,215.
- `prefer: BuildPreference`
- `label: str`

### `Topology`

```
export open enum Topology
```

Primitive topology.

Variants:

- `PointList`
- `LineList`
- `LineStrip`
- `TriangleList`
- `TriangleStrip`

### `TrailingZeros`

```
export gpu TrailingZeros(x: u32): u32
```

### `TriangleCounts`

```
export struct TriangleCounts
```

The size of one triangle geometry: its vertices and its u32 indices,
three to a triangle.

Fields:

- `vertices: int`
- `indices: int`

### `TriangleGeometry`

```
export struct TriangleGeometry
```

One opaque triangle geometry of a build: f32 x, y, z positions and u32
indices in buffers with accel_input usage. Every index must be below
vertex_count and every position finite. The library cannot see either. An
index past the end makes the build itself invalid: the GPU reads memory
outside the geometry, and the device may be lost. Check indices that come
from outside the program before they are uploaded.

Fields:

- `vertices: &Buffer`
- `vertex_offset: int`: Where the first position starts, a multiple of 4.
- `vertex_stride: int`: Bytes from one position to the next: at least 12, a multiple of 4.
- `vertex_count: int`
- `indices: &Buffer`
- `index_offset: int`: Where the first index starts, a multiple of 4.
- `index_count: int`: Three to a triangle.

### `TruncF32`

```
export gpu TruncF32(x: f32): f32
```

### `TruncF32ToI32`

```
export gpu TruncF32ToI32(x: f32): i32
```

### `TruncF32ToU32`

```
export gpu TruncF32ToU32(x: f32): u32
```

### `TwoPiF32`

```
export const TwoPiF32: f32 = 6.28318548
```

### `TypedBuffer`

```
export linear struct TypedBuffer[T: Plain]
```

A typed GPU buffer of `len` elements of plain type `T`. Linear: end it with
`Close(mut dev)`.

### `TypedBuffer.Bound`

```
export TypedBuffer[T].Bound(&self): Bound from self
```

- Flows: The result borrows from self.

Returns a `Bound.Buffer` covering the entire typed buffer. O(1).

### `TypedBuffer.Buffer`

```
export TypedBuffer[T].Buffer(&self): &Buffer from self
```

- Flows: The result borrows from self.

Underlying `Buffer` handle. O(1).

### `TypedBuffer.ByteSize`

```
export TypedBuffer[T].ByteSize(&self): int
```

Total byte size of this buffer. O(1).

### `TypedBuffer.Close`

```
export TypedBuffer[T].Close(self, dev: mut Device)
```

Releases the underlying buffer on `dev`. O(1).

### `TypedBuffer.Len`

```
export TypedBuffer[T].Len(&self): int
```

Number of `T` elements in this buffer. O(1).

### `Uint8x2`

```
export struct Uint8x2
```

Fields:

- `x: u8`
- `y: u8`

### `Uint8x4`

```
export struct Uint8x4
```

Fields:

- `x: u8`
- `y: u8`
- `z: u8`
- `w: u8`

### `Uniform`

```
export struct Uniform[const G: int, const B: int, T: Plain]
```

### `Uniform.Get`

```
export gpu Uniform[G, B, T].Get(&self): T
```

- Flows: The result borrows what self refers to; self is free after the call.

### `Unorm16x2`

```
export struct Unorm16x2
```

Fields:

- `r: u16`
- `g: u16`

### `Unorm16x4`

```
export struct Unorm16x4
```

Fields:

- `r: u16`
- `g: u16`
- `b: u16`
- `a: u16`

### `Unorm8x2`

```
export struct Unorm8x2
```

Fields:

- `r: u8`
- `g: u8`

### `Unorm8x2.ToVec2f`

```
export gpu Unorm8x2.ToVec2f(self): Vec2f
```

### `Unorm8x4`

```
export struct Unorm8x4
```

Fields:

- `r: u8`
- `g: u8`
- `b: u8`
- `a: u8`

### `Unorm8x4.ToVec4f`

```
export gpu Unorm8x4.ToVec4f(self): Vec4f
```

### `UnpackHalf2x16`

```
export gpu UnpackHalf2x16(p: u32): Vec2f
```

### `UnpackSnorm2x16`

```
export gpu UnpackSnorm2x16(p: u32): Vec2f
```

### `UnpackSnorm4x8`

```
export gpu UnpackSnorm4x8(p: u32): Vec4f
```

### `UnpackUnorm2x16`

```
export gpu UnpackUnorm2x16(p: u32): Vec2f
```

### `UnpackUnorm4x8`

```
export gpu UnpackUnorm4x8(p: u32): Vec4f
```

### `Unsupported`

```
export error Unsupported
```

This target, backend, adapter or format cannot do it.

### `V2`

```
export gpu V2(x: f32, y: f32): Vec2f
```

### `V2h`

```
export gpu V2h(x: F16, y: F16): Vec2h
```

### `V2i`

```
export gpu V2i(x: i32, y: i32): Vec2i
```

### `V2u`

```
export gpu V2u(x: u32, y: u32): Vec2u
```

### `V3`

```
export gpu V3(x: f32, y: f32, z: f32): Vec3f
```

### `V3h`

```
export gpu V3h(x: F16, y: F16, z: F16): Vec3h
```

### `V3i`

```
export gpu V3i(x: i32, y: i32, z: i32): Vec3i
```

### `V3u`

```
export gpu V3u(x: u32, y: u32, z: u32): Vec3u
```

### `V4`

```
export gpu V4(x: f32, y: f32, z: f32, w: f32): Vec4f
```

### `V4h`

```
export gpu V4h(x: F16, y: F16, z: F16, w: F16): Vec4h
```

### `V4i`

```
export gpu V4i(x: i32, y: i32, z: i32, w: i32): Vec4i
```

### `V4u`

```
export gpu V4u(x: u32, y: u32, z: u32, w: u32): Vec4u
```

### `Vec2b`

```
export struct Vec2b
```

Fields:

- `x: bool`
- `y: bool`

### `Vec2b.All`

```
export gpu Vec2b.All(self): bool
```

### `Vec2b.And`

```
export gpu Vec2b.And(self, o: Vec2b): Vec2b
```

### `Vec2b.Any`

```
export gpu Vec2b.Any(self): bool
```

### `Vec2b.Get`

```
export gpu Vec2b.Get(self, i: u32): bool
```

### `Vec2b.Not`

```
export gpu Vec2b.Not(self): Vec2b
```

### `Vec2b.Or`

```
export gpu Vec2b.Or(self, o: Vec2b): Vec2b
```

### `Vec2b.Set`

```
export gpu Vec2b.Set(mut self, i: u32, v: bool)
```

### `Vec2f`

```
export struct Vec2f
```

Fields:

- `x: f32`
- `y: f32`

### `Vec2f.Abs`

```
export gpu Vec2f.Abs(self): Vec2f
```

### `Vec2f.Add`

```
export gpu Vec2f.Add(self, o: Vec2f): Vec2f
```

### `Vec2f.AddScalar`

```
export gpu Vec2f.AddScalar(self, s: f32): Vec2f
```

### `Vec2f.Ceil`

```
export gpu Vec2f.Ceil(self): Vec2f
```

### `Vec2f.Clamp`

```
export gpu Vec2f.Clamp(self, lo: Vec2f, hi: Vec2f): Vec2f
```

### `Vec2f.Div`

```
export gpu Vec2f.Div(self, o: Vec2f): Vec2f
```

### `Vec2f.DivScalar`

```
export gpu Vec2f.DivScalar(self, s: f32): Vec2f
```

### `Vec2f.Dot`

```
export gpu Vec2f.Dot(self, o: Vec2f): f32
```

### `Vec2f.Eq`

```
export gpu Vec2f.Eq(self, o: Vec2f): bool
```

### `Vec2f.Floor`

```
export gpu Vec2f.Floor(self): Vec2f
```

### `Vec2f.Fract`

```
export gpu Vec2f.Fract(self): Vec2f
```

### `Vec2f.Ge`

```
export gpu Vec2f.Ge(self, o: Vec2f): Vec2b
```

### `Vec2f.Get`

```
export gpu Vec2f.Get(self, i: u32): f32
```

### `Vec2f.Gt`

```
export gpu Vec2f.Gt(self, o: Vec2f): Vec2b
```

### `Vec2f.Le`

```
export gpu Vec2f.Le(self, o: Vec2f): Vec2b
```

### `Vec2f.Length`

```
export gpu Vec2f.Length(self): f32
```

### `Vec2f.LengthSq`

```
export gpu Vec2f.LengthSq(self): f32
```

### `Vec2f.Lerp`

```
export gpu Vec2f.Lerp(self, o: Vec2f, t: f32): Vec2f
```

### `Vec2f.Lt`

```
export gpu Vec2f.Lt(self, o: Vec2f): Vec2b
```

### `Vec2f.Max`

```
export gpu Vec2f.Max(self, o: Vec2f): Vec2f
```

### `Vec2f.Min`

```
export gpu Vec2f.Min(self, o: Vec2f): Vec2f
```

### `Vec2f.Mul`

```
export gpu Vec2f.Mul(self, o: Vec2f): Vec2f
```

### `Vec2f.MulScalar`

```
export gpu Vec2f.MulScalar(self, s: f32): Vec2f
```

### `Vec2f.Ne`

```
export gpu Vec2f.Ne(self, o: Vec2f): bool
```

### `Vec2f.Neg`

```
export gpu Vec2f.Neg(self): Vec2f
```

### `Vec2f.Normalize`

```
export gpu Vec2f.Normalize(self): Vec2f
```

### `Vec2f.NormalizeOr`

```
export gpu Vec2f.NormalizeOr(self, fallback: Vec2f): Vec2f
```

### `Vec2f.Saturate`

```
export gpu Vec2f.Saturate(self): Vec2f
```

### `Vec2f.Set`

```
export gpu Vec2f.Set(mut self, i: u32, v: f32)
```

### `Vec2f.Splat`

```
export gpu Vec2f.Splat(v: f32): Vec2f
```

### `Vec2f.Sub`

```
export gpu Vec2f.Sub(self, o: Vec2f): Vec2f
```

### `Vec2f.SubScalar`

```
export gpu Vec2f.SubScalar(self, s: f32): Vec2f
```

### `Vec2f.ToF16`

```
export gpu Vec2f.ToF16(self): Vec2h
```

### `Vec2f.ToI32`

```
export gpu Vec2f.ToI32(self): Vec2i
```

### `Vec2f.ToU32`

```
export gpu Vec2f.ToU32(self): Vec2u
```

### `Vec2h`

```
export struct Vec2h
```

Fields:

- `x: F16`
- `y: F16`

### `Vec2h.Add`

```
export gpu Vec2h.Add(self, o: Vec2h): Vec2h
```

### `Vec2h.Div`

```
export gpu Vec2h.Div(self, o: Vec2h): Vec2h
```

### `Vec2h.Dot`

```
export gpu Vec2h.Dot(self, o: Vec2h): F16
```

### `Vec2h.Get`

```
export gpu Vec2h.Get(self, i: u32): F16
```

### `Vec2h.Mul`

```
export gpu Vec2h.Mul(self, o: Vec2h): Vec2h
```

### `Vec2h.MulScalar`

```
export gpu Vec2h.MulScalar(self, s: F16): Vec2h
```

### `Vec2h.Neg`

```
export gpu Vec2h.Neg(self): Vec2h
```

### `Vec2h.Set`

```
export gpu Vec2h.Set(mut self, i: u32, v: F16)
```

### `Vec2h.Splat`

```
export gpu Vec2h.Splat(v: F16): Vec2h
```

### `Vec2h.Sub`

```
export gpu Vec2h.Sub(self, o: Vec2h): Vec2h
```

### `Vec2h.ToF32`

```
export gpu Vec2h.ToF32(self): Vec2f
```

### `Vec2i`

```
export struct Vec2i
```

Fields:

- `x: i32`
- `y: i32`

### `Vec2i.Add`

```
export gpu Vec2i.Add(self, o: Vec2i): Vec2i
```

### `Vec2i.Eq`

```
export gpu Vec2i.Eq(self, o: Vec2i): bool
```

### `Vec2i.Get`

```
export gpu Vec2i.Get(self, i: u32): i32
```

### `Vec2i.Mul`

```
export gpu Vec2i.Mul(self, o: Vec2i): Vec2i
```

### `Vec2i.Ne`

```
export gpu Vec2i.Ne(self, o: Vec2i): bool
```

### `Vec2i.Neg`

```
export gpu Vec2i.Neg(self): Vec2i
```

### `Vec2i.Set`

```
export gpu Vec2i.Set(mut self, i: u32, v: i32)
```

### `Vec2i.Splat`

```
export gpu Vec2i.Splat(v: i32): Vec2i
```

### `Vec2i.Sub`

```
export gpu Vec2i.Sub(self, o: Vec2i): Vec2i
```

### `Vec2i.ToF32`

```
export gpu Vec2i.ToF32(self): Vec2f
```

### `Vec2u`

```
export struct Vec2u
```

Fields:

- `x: u32`
- `y: u32`

### `Vec2u.Add`

```
export gpu Vec2u.Add(self, o: Vec2u): Vec2u
```

### `Vec2u.Eq`

```
export gpu Vec2u.Eq(self, o: Vec2u): bool
```

### `Vec2u.Get`

```
export gpu Vec2u.Get(self, i: u32): u32
```

### `Vec2u.Mul`

```
export gpu Vec2u.Mul(self, o: Vec2u): Vec2u
```

### `Vec2u.Ne`

```
export gpu Vec2u.Ne(self, o: Vec2u): bool
```

### `Vec2u.Set`

```
export gpu Vec2u.Set(mut self, i: u32, v: u32)
```

### `Vec2u.Splat`

```
export gpu Vec2u.Splat(v: u32): Vec2u
```

### `Vec2u.Sub`

```
export gpu Vec2u.Sub(self, o: Vec2u): Vec2u
```

### `Vec2u.ToF32`

```
export gpu Vec2u.ToF32(self): Vec2f
```

### `Vec3b`

```
export struct Vec3b
```

Fields:

- `x: bool`
- `y: bool`
- `z: bool`

### `Vec3b.All`

```
export gpu Vec3b.All(self): bool
```

### `Vec3b.And`

```
export gpu Vec3b.And(self, o: Vec3b): Vec3b
```

### `Vec3b.Any`

```
export gpu Vec3b.Any(self): bool
```

### `Vec3b.Get`

```
export gpu Vec3b.Get(self, i: u32): bool
```

### `Vec3b.Not`

```
export gpu Vec3b.Not(self): Vec3b
```

### `Vec3b.Or`

```
export gpu Vec3b.Or(self, o: Vec3b): Vec3b
```

### `Vec3b.Set`

```
export gpu Vec3b.Set(mut self, i: u32, v: bool)
```

### `Vec3f`

```
export struct Vec3f
```

Fields:

- `x: f32`
- `y: f32`
- `z: f32`

### `Vec3f.Abs`

```
export gpu Vec3f.Abs(self): Vec3f
```

### `Vec3f.Add`

```
export gpu Vec3f.Add(self, o: Vec3f): Vec3f
```

### `Vec3f.AddScalar`

```
export gpu Vec3f.AddScalar(self, s: f32): Vec3f
```

### `Vec3f.Ceil`

```
export gpu Vec3f.Ceil(self): Vec3f
```

### `Vec3f.Clamp`

```
export gpu Vec3f.Clamp(self, lo: Vec3f, hi: Vec3f): Vec3f
```

### `Vec3f.Cross`

```
export gpu Vec3f.Cross(self, o: Vec3f): Vec3f
```

### `Vec3f.Div`

```
export gpu Vec3f.Div(self, o: Vec3f): Vec3f
```

### `Vec3f.DivScalar`

```
export gpu Vec3f.DivScalar(self, s: f32): Vec3f
```

### `Vec3f.Dot`

```
export gpu Vec3f.Dot(self, o: Vec3f): f32
```

### `Vec3f.Eq`

```
export gpu Vec3f.Eq(self, o: Vec3f): bool
```

### `Vec3f.Floor`

```
export gpu Vec3f.Floor(self): Vec3f
```

### `Vec3f.Fract`

```
export gpu Vec3f.Fract(self): Vec3f
```

### `Vec3f.FromV2`

```
export gpu Vec3f.FromV2(xy: Vec2f, z: f32): Vec3f
```

### `Vec3f.Ge`

```
export gpu Vec3f.Ge(self, o: Vec3f): Vec3b
```

### `Vec3f.Get`

```
export gpu Vec3f.Get(self, i: u32): f32
```

### `Vec3f.Gt`

```
export gpu Vec3f.Gt(self, o: Vec3f): Vec3b
```

### `Vec3f.Le`

```
export gpu Vec3f.Le(self, o: Vec3f): Vec3b
```

### `Vec3f.Length`

```
export gpu Vec3f.Length(self): f32
```

### `Vec3f.LengthSq`

```
export gpu Vec3f.LengthSq(self): f32
```

### `Vec3f.Lerp`

```
export gpu Vec3f.Lerp(self, o: Vec3f, t: f32): Vec3f
```

### `Vec3f.Lt`

```
export gpu Vec3f.Lt(self, o: Vec3f): Vec3b
```

### `Vec3f.Max`

```
export gpu Vec3f.Max(self, o: Vec3f): Vec3f
```

### `Vec3f.Min`

```
export gpu Vec3f.Min(self, o: Vec3f): Vec3f
```

### `Vec3f.Mul`

```
export gpu Vec3f.Mul(self, o: Vec3f): Vec3f
```

### `Vec3f.MulScalar`

```
export gpu Vec3f.MulScalar(self, s: f32): Vec3f
```

### `Vec3f.Ne`

```
export gpu Vec3f.Ne(self, o: Vec3f): bool
```

### `Vec3f.Neg`

```
export gpu Vec3f.Neg(self): Vec3f
```

### `Vec3f.Normalize`

```
export gpu Vec3f.Normalize(self): Vec3f
```

### `Vec3f.NormalizeOr`

```
export gpu Vec3f.NormalizeOr(self, fallback: Vec3f): Vec3f
```

### `Vec3f.Reflect`

```
export gpu Vec3f.Reflect(self, n: Vec3f): Vec3f
```

### `Vec3f.Refract`

```
export gpu Vec3f.Refract(self, n: Vec3f, eta: f32): Vec3f
```

### `Vec3f.Saturate`

```
export gpu Vec3f.Saturate(self): Vec3f
```

### `Vec3f.Set`

```
export gpu Vec3f.Set(mut self, i: u32, v: f32)
```

### `Vec3f.Splat`

```
export gpu Vec3f.Splat(v: f32): Vec3f
```

### `Vec3f.Sub`

```
export gpu Vec3f.Sub(self, o: Vec3f): Vec3f
```

### `Vec3f.SubScalar`

```
export gpu Vec3f.SubScalar(self, s: f32): Vec3f
```

### `Vec3f.ToF16`

```
export gpu Vec3f.ToF16(self): Vec3h
```

### `Vec3f.Xy`

```
export gpu Vec3f.Xy(self): Vec2f
```

### `Vec3f.Xz`

```
export gpu Vec3f.Xz(self): Vec2f
```

### `Vec3f.Yz`

```
export gpu Vec3f.Yz(self): Vec2f
```

### `Vec3h`

```
export struct Vec3h
```

Fields:

- `x: F16`
- `y: F16`
- `z: F16`

### `Vec3h.Add`

```
export gpu Vec3h.Add(self, o: Vec3h): Vec3h
```

### `Vec3h.Div`

```
export gpu Vec3h.Div(self, o: Vec3h): Vec3h
```

### `Vec3h.Get`

```
export gpu Vec3h.Get(self, i: u32): F16
```

### `Vec3h.Mul`

```
export gpu Vec3h.Mul(self, o: Vec3h): Vec3h
```

### `Vec3h.MulScalar`

```
export gpu Vec3h.MulScalar(self, s: F16): Vec3h
```

### `Vec3h.Neg`

```
export gpu Vec3h.Neg(self): Vec3h
```

### `Vec3h.Set`

```
export gpu Vec3h.Set(mut self, i: u32, v: F16)
```

### `Vec3h.Splat`

```
export gpu Vec3h.Splat(v: F16): Vec3h
```

### `Vec3h.Sub`

```
export gpu Vec3h.Sub(self, o: Vec3h): Vec3h
```

### `Vec3h.ToF32`

```
export gpu Vec3h.ToF32(self): Vec3f
```

### `Vec3i`

```
export struct Vec3i
```

Fields:

- `x: i32`
- `y: i32`
- `z: i32`

### `Vec3i.Add`

```
export gpu Vec3i.Add(self, o: Vec3i): Vec3i
```

### `Vec3i.Eq`

```
export gpu Vec3i.Eq(self, o: Vec3i): bool
```

### `Vec3i.Get`

```
export gpu Vec3i.Get(self, i: u32): i32
```

### `Vec3i.Mul`

```
export gpu Vec3i.Mul(self, o: Vec3i): Vec3i
```

### `Vec3i.Ne`

```
export gpu Vec3i.Ne(self, o: Vec3i): bool
```

### `Vec3i.Neg`

```
export gpu Vec3i.Neg(self): Vec3i
```

### `Vec3i.Set`

```
export gpu Vec3i.Set(mut self, i: u32, v: i32)
```

### `Vec3i.Splat`

```
export gpu Vec3i.Splat(v: i32): Vec3i
```

### `Vec3i.Sub`

```
export gpu Vec3i.Sub(self, o: Vec3i): Vec3i
```

### `Vec3i.ToF32`

```
export gpu Vec3i.ToF32(self): Vec3f
```

### `Vec3u`

```
export struct Vec3u
```

Fields:

- `x: u32`
- `y: u32`
- `z: u32`

### `Vec3u.Add`

```
export gpu Vec3u.Add(self, o: Vec3u): Vec3u
```

### `Vec3u.Eq`

```
export gpu Vec3u.Eq(self, o: Vec3u): bool
```

### `Vec3u.Get`

```
export gpu Vec3u.Get(self, i: u32): u32
```

### `Vec3u.Mul`

```
export gpu Vec3u.Mul(self, o: Vec3u): Vec3u
```

### `Vec3u.Ne`

```
export gpu Vec3u.Ne(self, o: Vec3u): bool
```

### `Vec3u.Set`

```
export gpu Vec3u.Set(mut self, i: u32, v: u32)
```

### `Vec3u.Splat`

```
export gpu Vec3u.Splat(v: u32): Vec3u
```

### `Vec3u.Sub`

```
export gpu Vec3u.Sub(self, o: Vec3u): Vec3u
```

### `Vec3u.ToF32`

```
export gpu Vec3u.ToF32(self): Vec3f
```

### `Vec4b`

```
export struct Vec4b
```

Fields:

- `x: bool`
- `y: bool`
- `z: bool`
- `w: bool`

### `Vec4b.All`

```
export gpu Vec4b.All(self): bool
```

### `Vec4b.And`

```
export gpu Vec4b.And(self, o: Vec4b): Vec4b
```

### `Vec4b.Any`

```
export gpu Vec4b.Any(self): bool
```

### `Vec4b.Get`

```
export gpu Vec4b.Get(self, i: u32): bool
```

### `Vec4b.Not`

```
export gpu Vec4b.Not(self): Vec4b
```

### `Vec4b.Or`

```
export gpu Vec4b.Or(self, o: Vec4b): Vec4b
```

### `Vec4b.Set`

```
export gpu Vec4b.Set(mut self, i: u32, v: bool)
```

### `Vec4f`

```
export struct Vec4f
```

Fields:

- `x: f32`
- `y: f32`
- `z: f32`
- `w: f32`

### `Vec4f.Abs`

```
export gpu Vec4f.Abs(self): Vec4f
```

### `Vec4f.Add`

```
export gpu Vec4f.Add(self, o: Vec4f): Vec4f
```

### `Vec4f.AddScalar`

```
export gpu Vec4f.AddScalar(self, s: f32): Vec4f
```

### `Vec4f.Clamp`

```
export gpu Vec4f.Clamp(self, lo: Vec4f, hi: Vec4f): Vec4f
```

### `Vec4f.Div`

```
export gpu Vec4f.Div(self, o: Vec4f): Vec4f
```

### `Vec4f.DivScalar`

```
export gpu Vec4f.DivScalar(self, s: f32): Vec4f
```

### `Vec4f.Dot`

```
export gpu Vec4f.Dot(self, o: Vec4f): f32
```

### `Vec4f.Eq`

```
export gpu Vec4f.Eq(self, o: Vec4f): bool
```

### `Vec4f.FromV2`

```
export gpu Vec4f.FromV2(xy: Vec2f, zw: Vec2f): Vec4f
```

### `Vec4f.FromV3`

```
export gpu Vec4f.FromV3(xyz: Vec3f, w: f32): Vec4f
```

### `Vec4f.Ge`

```
export gpu Vec4f.Ge(self, o: Vec4f): Vec4b
```

### `Vec4f.Get`

```
export gpu Vec4f.Get(self, i: u32): f32
```

### `Vec4f.Gt`

```
export gpu Vec4f.Gt(self, o: Vec4f): Vec4b
```

### `Vec4f.Le`

```
export gpu Vec4f.Le(self, o: Vec4f): Vec4b
```

### `Vec4f.Length`

```
export gpu Vec4f.Length(self): f32
```

### `Vec4f.LengthSq`

```
export gpu Vec4f.LengthSq(self): f32
```

### `Vec4f.Lerp`

```
export gpu Vec4f.Lerp(self, o: Vec4f, t: f32): Vec4f
```

### `Vec4f.Lt`

```
export gpu Vec4f.Lt(self, o: Vec4f): Vec4b
```

### `Vec4f.Max`

```
export gpu Vec4f.Max(self, o: Vec4f): Vec4f
```

### `Vec4f.Min`

```
export gpu Vec4f.Min(self, o: Vec4f): Vec4f
```

### `Vec4f.Mul`

```
export gpu Vec4f.Mul(self, o: Vec4f): Vec4f
```

### `Vec4f.MulScalar`

```
export gpu Vec4f.MulScalar(self, s: f32): Vec4f
```

### `Vec4f.Ne`

```
export gpu Vec4f.Ne(self, o: Vec4f): bool
```

### `Vec4f.Neg`

```
export gpu Vec4f.Neg(self): Vec4f
```

### `Vec4f.Normalize`

```
export gpu Vec4f.Normalize(self): Vec4f
```

### `Vec4f.Rgb`

```
export gpu Vec4f.Rgb(self): Vec3f
```

### `Vec4f.Saturate`

```
export gpu Vec4f.Saturate(self): Vec4f
```

### `Vec4f.Set`

```
export gpu Vec4f.Set(mut self, i: u32, v: f32)
```

### `Vec4f.Splat`

```
export gpu Vec4f.Splat(v: f32): Vec4f
```

### `Vec4f.Sub`

```
export gpu Vec4f.Sub(self, o: Vec4f): Vec4f
```

### `Vec4f.SubScalar`

```
export gpu Vec4f.SubScalar(self, s: f32): Vec4f
```

### `Vec4f.ToF16`

```
export gpu Vec4f.ToF16(self): Vec4h
```

### `Vec4f.Xy`

```
export gpu Vec4f.Xy(self): Vec2f
```

### `Vec4f.Xyz`

```
export gpu Vec4f.Xyz(self): Vec3f
```

### `Vec4f.Zw`

```
export gpu Vec4f.Zw(self): Vec2f
```

### `Vec4h`

```
export struct Vec4h
```

Fields:

- `x: F16`
- `y: F16`
- `z: F16`
- `w: F16`

### `Vec4h.Add`

```
export gpu Vec4h.Add(self, o: Vec4h): Vec4h
```

### `Vec4h.Div`

```
export gpu Vec4h.Div(self, o: Vec4h): Vec4h
```

### `Vec4h.Dot`

```
export gpu Vec4h.Dot(self, o: Vec4h): F16
```

### `Vec4h.Get`

```
export gpu Vec4h.Get(self, i: u32): F16
```

### `Vec4h.Mul`

```
export gpu Vec4h.Mul(self, o: Vec4h): Vec4h
```

### `Vec4h.MulScalar`

```
export gpu Vec4h.MulScalar(self, s: F16): Vec4h
```

### `Vec4h.Neg`

```
export gpu Vec4h.Neg(self): Vec4h
```

### `Vec4h.Set`

```
export gpu Vec4h.Set(mut self, i: u32, v: F16)
```

### `Vec4h.Splat`

```
export gpu Vec4h.Splat(v: F16): Vec4h
```

### `Vec4h.Sub`

```
export gpu Vec4h.Sub(self, o: Vec4h): Vec4h
```

### `Vec4h.ToF32`

```
export gpu Vec4h.ToF32(self): Vec4f
```

### `Vec4i`

```
export struct Vec4i
```

Fields:

- `x: i32`
- `y: i32`
- `z: i32`
- `w: i32`

### `Vec4i.Add`

```
export gpu Vec4i.Add(self, o: Vec4i): Vec4i
```

### `Vec4i.Eq`

```
export gpu Vec4i.Eq(self, o: Vec4i): bool
```

### `Vec4i.Get`

```
export gpu Vec4i.Get(self, i: u32): i32
```

### `Vec4i.Mul`

```
export gpu Vec4i.Mul(self, o: Vec4i): Vec4i
```

### `Vec4i.Ne`

```
export gpu Vec4i.Ne(self, o: Vec4i): bool
```

### `Vec4i.Neg`

```
export gpu Vec4i.Neg(self): Vec4i
```

### `Vec4i.Set`

```
export gpu Vec4i.Set(mut self, i: u32, v: i32)
```

### `Vec4i.Splat`

```
export gpu Vec4i.Splat(v: i32): Vec4i
```

### `Vec4i.Sub`

```
export gpu Vec4i.Sub(self, o: Vec4i): Vec4i
```

### `Vec4i.ToF32`

```
export gpu Vec4i.ToF32(self): Vec4f
```

### `Vec4u`

```
export struct Vec4u
```

Fields:

- `x: u32`
- `y: u32`
- `z: u32`
- `w: u32`

### `Vec4u.Add`

```
export gpu Vec4u.Add(self, o: Vec4u): Vec4u
```

### `Vec4u.Eq`

```
export gpu Vec4u.Eq(self, o: Vec4u): bool
```

### `Vec4u.Get`

```
export gpu Vec4u.Get(self, i: u32): u32
```

### `Vec4u.Mul`

```
export gpu Vec4u.Mul(self, o: Vec4u): Vec4u
```

### `Vec4u.Ne`

```
export gpu Vec4u.Ne(self, o: Vec4u): bool
```

### `Vec4u.Set`

```
export gpu Vec4u.Set(mut self, i: u32, v: u32)
```

### `Vec4u.Splat`

```
export gpu Vec4u.Splat(v: u32): Vec4u
```

### `Vec4u.Sub`

```
export gpu Vec4u.Sub(self, o: Vec4u): Vec4u
```

### `Vec4u.ToF32`

```
export gpu Vec4u.ToF32(self): Vec4f
```

### `Vertex`

```
export struct Vertex[const Slot: int, V]
```

Fields:

- `val: V`

### `VertexAttribute`

```
export struct VertexAttribute
```

One vertex attribute: HLSL semantic LOC<location>, [[vk::location]].

Fields:

- `location: int`
- `format: VertexFormat`
- `offset: int`

### `VertexCtx`

```
export struct VertexCtx
```

### `VertexFormat`

```
export open enum VertexFormat
```

The vertex attribute formats: WebGPU's set, which has no 3-component 8-
or 16-bit formats (D3D12 has none).

Variants:

- `Uint8x2`
- `Uint8x4`
- `Sint8x2`
- `Sint8x4`
- `Unorm8x2`
- `Unorm8x4`
- `Snorm8x2`
- `Snorm8x4`
- `Uint16x2`
- `Uint16x4`
- `Sint16x2`
- `Sint16x4`
- `Unorm16x2`
- `Unorm16x4`
- `Snorm16x2`
- `Snorm16x4`
- `Float16x2`
- `Float16x4`
- `Float32`
- `Float32x2`
- `Float32x3`
- `Float32x4`
- `Uint32`
- `Uint32x2`
- `Uint32x3`
- `Uint32x4`
- `Sint32`
- `Sint32x2`
- `Sint32x3`
- `Sint32x4`

### `VertexId`

```
export struct VertexId
```

Fields:

- `value: u32`

### `VertexLayout`

```
export struct VertexLayout
```

The layout of one vertex buffer slot.

Fields:

- `stride: int`
- `step: StepMode`
- `attributes: []VertexAttribute`

### `VertexLayoutOf`

```
export VertexLayoutOf[V](step: StepMode): VertexLayout
```

Derives a VertexLayout from a struct whose fields use `Attr[Loc, T]`.

### `VertexOut`

```
export struct VertexOut[V]
```

Fields:

- `pos: Vec4f`
- `out: V`

### `ViewDesc`

```
export struct ViewDesc
```

A view's format, dimension and subresource range. Start from
DefaultViewDesc.

Fields:

- `format: ?TextureFormat`: none: the texture's format; else one of its view_formats.
- `dimension: ?ViewDimension`: none: D2 for one layer, D2Array for several.
- `aspect: Aspect`
- `first_mip: int`
- `mips: ?int`: none: every mip from first_mip.
- `first_layer: int`
- `layers: ?int`: none: every layer from first_layer.

### `ViewDimension`

```
export open enum ViewDimension
```

How a view sees its texture.

Variants:

- `D2`
- `D2Array`
- `Cube`
- `CubeArray`
- `D3`

### `Visibility`

```
export struct Visibility
```

The stages a binding is visible to.

Fields:

- `vertex: bool`
- `fragment: bool`
- `compute: bool`

### `WaveCtx`

```
export struct WaveCtx
```

Subgroup / wave capability token. Each method records only the exact
subgroup capability class it requires (`Basic`, `Vote`, `Arithmetic`,
`Ballot`, `Shuffle`, `ShuffleRelative`, `Quad`).

### `WaveCtx.AddF32`

```
export gpu WaveCtx.AddF32(self, v: f32): f32
```

### `WaveCtx.AddI32`

```
export gpu WaveCtx.AddI32(self, v: i32): i32
```

### `WaveCtx.AddU32`

```
export gpu WaveCtx.AddU32(self, v: u32): u32
```

### `WaveCtx.All`

```
export gpu WaveCtx.All(self, cond: bool): bool
```

### `WaveCtx.AllEqualU32`

```
export gpu WaveCtx.AllEqualU32(self, v: u32): bool
```

### `WaveCtx.Any`

```
export gpu WaveCtx.Any(self, cond: bool): bool
```

### `WaveCtx.Ballot`

```
export gpu WaveCtx.Ballot(self, cond: bool): Vec4u
```

### `WaveCtx.BallotBitCount`

```
export gpu WaveCtx.BallotBitCount(self, mask: Vec4u): u32
```

### `WaveCtx.BallotFindLsb`

```
export gpu WaveCtx.BallotFindLsb(self, mask: Vec4u): u32
```

### `WaveCtx.Barrier`

```
export gpu WaveCtx.Barrier(self)
```

### `WaveCtx.BitAndU32`

```
export gpu WaveCtx.BitAndU32(self, v: u32): u32
```

### `WaveCtx.BitOrU32`

```
export gpu WaveCtx.BitOrU32(self, v: u32): u32
```

### `WaveCtx.BitXorU32`

```
export gpu WaveCtx.BitXorU32(self, v: u32): u32
```

### `WaveCtx.BroadcastF32`

```
export gpu WaveCtx.BroadcastF32(self, v: f32, lane: u32): f32
```

### `WaveCtx.BroadcastFirstF32`

```
export gpu WaveCtx.BroadcastFirstF32(self, v: f32): f32
```

### `WaveCtx.BroadcastFirstU32`

```
export gpu WaveCtx.BroadcastFirstU32(self, v: u32): u32
```

### `WaveCtx.BroadcastU32`

```
export gpu WaveCtx.BroadcastU32(self, v: u32, lane: u32): u32
```

### `WaveCtx.IsFirst`

```
export gpu WaveCtx.IsFirst(self): bool
```

### `WaveCtx.LaneIndex`

```
export gpu WaveCtx.LaneIndex(self): u32
```

### `WaveCtx.MaxF32`

```
export gpu WaveCtx.MaxF32(self, v: f32): f32
```

### `WaveCtx.MaxI32`

```
export gpu WaveCtx.MaxI32(self, v: i32): i32
```

### `WaveCtx.MaxU32`

```
export gpu WaveCtx.MaxU32(self, v: u32): u32
```

### `WaveCtx.MinF32`

```
export gpu WaveCtx.MinF32(self, v: f32): f32
```

### `WaveCtx.MinI32`

```
export gpu WaveCtx.MinI32(self, v: i32): i32
```

### `WaveCtx.MinU32`

```
export gpu WaveCtx.MinU32(self, v: u32): u32
```

### `WaveCtx.NumSubgroups`

```
export gpu WaveCtx.NumSubgroups(self): u32
```

### `WaveCtx.PrefixAddF32`

```
export gpu WaveCtx.PrefixAddF32(self, v: f32): f32
```

### `WaveCtx.PrefixAddU32`

```
export gpu WaveCtx.PrefixAddU32(self, v: u32): u32
```

### `WaveCtx.PrefixCountBits`

```
export gpu WaveCtx.PrefixCountBits(self, cond: bool): u32
```

### `WaveCtx.QuadSwapDiagonal`

```
export gpu WaveCtx.QuadSwapDiagonal(self, v: f32): f32
```

### `WaveCtx.QuadSwapX`

```
export gpu WaveCtx.QuadSwapX(self, v: f32): f32
```

### `WaveCtx.QuadSwapY`

```
export gpu WaveCtx.QuadSwapY(self, v: f32): f32
```

### `WaveCtx.ShuffleDownF32`

```
export gpu WaveCtx.ShuffleDownF32(self, v: f32, delta: u32): f32
```

### `WaveCtx.ShuffleF32`

```
export gpu WaveCtx.ShuffleF32(self, v: f32, lane: u32): f32
```

### `WaveCtx.ShuffleU32`

```
export gpu WaveCtx.ShuffleU32(self, v: u32, lane: u32): u32
```

### `WaveCtx.ShuffleUpF32`

```
export gpu WaveCtx.ShuffleUpF32(self, v: f32, delta: u32): f32
```

### `WaveCtx.ShuffleXorF32`

```
export gpu WaveCtx.ShuffleXorF32(self, v: f32, mask: u32): f32
```

### `WaveCtx.ShuffleXorU32`

```
export gpu WaveCtx.ShuffleXorU32(self, v: u32, mask: u32): u32
```

### `WaveCtx.Size`

```
export gpu WaveCtx.Size(self): u32
```

### `WaveCtx.SubgroupId`

```
export gpu WaveCtx.SubgroupId(self): u32
```

### `WaveReduceAddF32`

```
export gpu WaveReduceAddF32[const MaxWaves: int](
    ctx: ComputeCtx,
    wave: WaveCtx,
    partials: mut Workgroup[[MaxWaves]f32],
    local_idx: u32,
    val: f32,
): f32
```

Portable multi-stage wave-accelerated workgroup f32 sum reduction.

Uses genuine `WaveCtx.SubgroupId()` and `WaveCtx.NumSubgroups()` rather than
dividing `local_idx` by wave width. Handles varying subgroup widths (4..128),
partial waves, non-power-of-two workgroup sizes, and even workgroups whose
wave count exceeds `MaxWaves` (reducing in uniform batches of `MaxWaves`).
Requires `Feature.SubgroupBasic` and `Feature.SubgroupArithmetic`.

### `WaveReduceAddU32`

```
export gpu WaveReduceAddU32[const MaxWaves: int](
    ctx: ComputeCtx,
    wave: WaveCtx,
    partials: mut Workgroup[[MaxWaves]u32],
    local_idx: u32,
    val: u32,
): u32
```

Portable multi-stage wave-accelerated workgroup u32 sum reduction.

### `WaveReduceMaxF32`

```
export gpu WaveReduceMaxF32[const MaxWaves: int](
    ctx: ComputeCtx,
    wave: WaveCtx,
    partials: mut Workgroup[[MaxWaves]f32],
    local_idx: u32,
    val: f32,
): f32
```

Portable multi-stage wave-accelerated workgroup f32 maximum reduction.

### `When`

```
export struct When[const Enabled: bool, T]
```

Compile-time conditional value or shader resource binding.
When `Enabled` is `false`, occupies 0 bytes (align 1) in structs and is
completely omitted from shader bindings, SPIR-V, and HLSL.
When `Enabled` is `true`, has the exact layout and behavior of `T`.

### `When.Get`

```
export gpu When[Enabled, T].Get(&self): T from self
```

- Flows: The result borrows from self.

### `When.IsPresent`

```
export gpu When[Enabled, T].IsPresent(&self): bool
```

### `When.None`

```
export gpu When[Enabled, T].None(): When[Enabled, T]
```

### `When.Set`

```
export gpu When[Enabled, T].Set(mut self, v: T into self)
```

### `When.Some`

```
export gpu When[Enabled, T].Some(v: T): When[Enabled, T] from v
```

- Flows: The result borrows from v.

### `Workgroup`

```
export struct Workgroup[T: Plain]
```

### `Workgroup.AtomicAdd`

```
export gpu Workgroup[T].AtomicAdd(mut self, val: T): T
```

- Flows: The result borrows from val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicAddAt`

```
export gpu Workgroup[T].AtomicAddAt[E: Plain](mut self, idx: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicAddAt2`

```
export gpu Workgroup[T].AtomicAddAt2[E: Plain](mut self, i: u32, j: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicAnd`

```
export gpu Workgroup[T].AtomicAnd(mut self, val: T): T
```

- Flows: The result borrows from val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicAndAt`

```
export gpu Workgroup[T].AtomicAndAt[E: Plain](mut self, idx: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicCompareExchange`

```
export gpu Workgroup[T].AtomicCompareExchange(mut self, cmp: T, val: T): T
```

- Flows: The result borrows from cmp and val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicCompareExchangeAt`

```
export gpu Workgroup[T].AtomicCompareExchangeAt[E: Plain](mut self, idx: u32, cmp: E, val: E): E
```

- Flows: The result borrows from cmp and val.

### `Workgroup.AtomicCompareExchangeAt2`

```
export gpu Workgroup[T].AtomicCompareExchangeAt2[E: Plain](mut self, i: u32, j: u32, cmp: E, val: E): E
```

- Flows: The result borrows from cmp and val.

### `Workgroup.AtomicExchange`

```
export gpu Workgroup[T].AtomicExchange(mut self, val: T): T
```

- Flows: The result borrows from val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicExchangeAt`

```
export gpu Workgroup[T].AtomicExchangeAt[E: Plain](mut self, idx: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicExchangeAt2`

```
export gpu Workgroup[T].AtomicExchangeAt2[E: Plain](mut self, i: u32, j: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicMax`

```
export gpu Workgroup[T].AtomicMax(mut self, val: T): T
```

- Flows: The result borrows from val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicMaxAt`

```
export gpu Workgroup[T].AtomicMaxAt[E: Plain](mut self, idx: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicMaxAt2`

```
export gpu Workgroup[T].AtomicMaxAt2[E: Plain](mut self, i: u32, j: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicMin`

```
export gpu Workgroup[T].AtomicMin(mut self, val: T): T
```

- Flows: The result borrows from val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicMinAt`

```
export gpu Workgroup[T].AtomicMinAt[E: Plain](mut self, idx: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicMinAt2`

```
export gpu Workgroup[T].AtomicMinAt2[E: Plain](mut self, i: u32, j: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicOr`

```
export gpu Workgroup[T].AtomicOr(mut self, val: T): T
```

- Flows: The result borrows from val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicOrAt`

```
export gpu Workgroup[T].AtomicOrAt[E: Plain](mut self, idx: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicSub`

```
export gpu Workgroup[T].AtomicSub(mut self, val: T): T
```

- Flows: The result borrows from val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicSubAt`

```
export gpu Workgroup[T].AtomicSubAt[E: Plain](mut self, idx: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.AtomicXor`

```
export gpu Workgroup[T].AtomicXor(mut self, val: T): T
```

- Flows: The result borrows from val. The result borrows what self refers to; self is free after the call.

### `Workgroup.AtomicXorAt`

```
export gpu Workgroup[T].AtomicXorAt[E: Plain](mut self, idx: u32, val: E): E
```

- Flows: The result borrows from val.

### `Workgroup.Get`

```
export gpu Workgroup[T].Get(&self): T
```

- Flows: The result borrows what self refers to; self is free after the call.

### `Workgroup.GetAt`

```
export gpu Workgroup[T].GetAt[E: Plain](&self, idx: u32): E
```

### `Workgroup.GetAt2`

```
export gpu Workgroup[T].GetAt2[E: Plain](&self, i: u32, j: u32): E
```

### `Workgroup.Set`

```
export gpu Workgroup[T].Set(mut self, val: T)
```

### `Workgroup.SetAt`

```
export gpu Workgroup[T].SetAt[E: Plain](mut self, idx: u32, val: E)
```

### `Workgroup.SetAt2`

```
export gpu Workgroup[T].SetAt2[E: Plain](mut self, i: u32, j: u32, val: E)
```

### `WorkgroupId`

```
export struct WorkgroupId
```

Fields:

- `xyz: Vec3u`

### `WorkgroupReduceAddF32`

```
export gpu WorkgroupReduceAddF32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]f32],
    local_idx: u32,
    val: f32,
): f32
```

Portable workgroup sum reduction for any workgroup size N >= 1 (power-of-two
or non-power-of-two). Requires zero subgroup features. Returns the full
workgroup sum to all invocations.

### `WorkgroupReduceAddU32`

```
export gpu WorkgroupReduceAddU32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]u32],
    local_idx: u32,
    val: u32,
): u32
```

Portable workgroup u32 sum reduction for any workgroup size N >= 1.

### `WorkgroupReduceMaxF32`

```
export gpu WorkgroupReduceMaxF32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]f32],
    local_idx: u32,
    val: f32,
): f32
```

Portable workgroup maximum reduction for any workgroup size N >= 1.

### `WorkgroupReduceMaxU32`

```
export gpu WorkgroupReduceMaxU32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]u32],
    local_idx: u32,
    val: u32,
): u32
```

Portable workgroup u32 maximum reduction for any workgroup size N >= 1.

### `WorkgroupReduceMinF32`

```
export gpu WorkgroupReduceMinF32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]f32],
    local_idx: u32,
    val: f32,
): f32
```

Portable workgroup minimum reduction for any workgroup size N >= 1.

### `WriteAll`

```
export const WriteAll: ColorWrites = ColorWrites(r: true, g: true, b: true, a: true)
```

Every channel.

<!-- api:end -->
