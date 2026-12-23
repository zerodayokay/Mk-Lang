// Why: a still and a movie must use the same camera, shading and colour transform.
// What: Genesis renders one PNG or streams a sequence of tightly packed RGBA frames.
// How: keep one compute pipeline and reuse one output buffer and readback slice.

import std.fs
import std.gpu
import std.image

const Help: str = "genesis live [vulkan|d3d12]\ngenesis still OUTPUT.png WIDTH PHASE [vulkan|d3d12]\ngenesis stream - WIDTH FRAMES [vulkan|d3d12]\nWIDTH is 160..4096. PHASE is 0..1000. FRAMES is 2..7200.\n"

struct Shot {
    width: u32
    height: u32
    phase: f32
    pixel: f32
}

MakeShot(width: int, height: int, phase: f32): Shot {
    return Shot(
        width: Cast[u32](width),
        height: Cast[u32](height),
        phase,
        pixel: 2.0 / Cast[f32](height),
    )
}

gpu Pixel(x: f32, y: f32, s: Shot): gpu.Vec4f {
    px := (x - 0.5 * Cast[f32](s.width)) * s.pixel
    py := 1.0 - y * s.pixel
    rgb := Scene(px, py, s.phase, s.pixel)
    return gpu.V4(rgb.x, rgb.y, rgb.z, 1.0)
}

shader compute(
    8,
    8,
    1,
) Draw(id: gpu.GlobalId, dst: gpu.StorageMut[0, 0, u32], shot: gpu.Immediate[Shot]) {
    s := shot.Get()
    x := id.X()
    y := id.Y()
    if x >= s.width || y >= s.height {
        return
    }
    color := Pixel(Cast[f32](x) + 0.5, Cast[f32](y) + 0.5, s)
    dst[y * s.width + x] = gpu.PackUnorm4x8(color)
}

struct Job {
    width: int
    height: int
    frames: int
    phase: f32
    path: str
    backend: gpu.Backend
}

Parse(args: []str): ?Job from args {
    live := args.Len() == 1 || (args.Len() >= 2 && args[1] == "live")
    count := if live { 2 } else { 5 }
    if args.Len() != 1 && args.Len() != count && args.Len() != count + 1 { return none }
    var be := gpu.Backend.Vulkan
    if args.Len() == count + 1 {
        if args[count] == "d3d12" { be = gpu.Backend.D3d12 } else if args[count] != "vulkan" { return none }
    }
    if live { return some(Job(width: 0, height: 0, frames: 0, phase: 0.0, path: "", backend: be)) }
    w := args[3].ParseInt() else return none
    n := args[4].ParseInt() else return none
    if w < 160 || w > 4096 { return none }
    width := Cast[int](w)
    height := ((width * 9 + 16) / 32) * 2
    if args[1] == "still" && args[2] != "-" && n >= 0 && n <= 1000 {
        return some(Job(
            width,
            height,
            frames: 1,
            phase: Cast[f32](n) / 1000.0,
            path: args[2],
            backend: be,
        ))
    }
    if args[1] == "stream" && args[2] == "-" && n >= 2 && n <= 7200 {
        return some(Job(width, height, frames: Cast[int](n), phase: 0.0, path: "-", backend: be))
    }
    return none
}

Render(sys: &System, dev: mut gpu.Device, job: Job): gpu.Error!bool {
    cs := gpu.ShaderOf(Draw)
    var usage := gpu.NoBufferUsage
    usage.storage = true
    usage.copy_src = true
    words := job.width * job.height
    dst := try dev.NewTypedBuffer[u32](words, usage, "film")
    defer dst.Close(dev)
    vis := gpu.Visibility(vertex: false, fragment: false, compute: true)
    layout := try dev.NewBindGroupLayoutFrom(&cs, 0, vis, "film")
    defer layout.Close(dev)
    k := try dev.NewKernel(sys.io, &cs, &[&layout], "Genesis")
    defer k.Close(dev)
    bg := try dev.NewBindGroup(&layout, &[gpu.BindEntry(binding: 0, bound: dst.Bound())], "frame")
    defer bg.Close(dev)
    var out := try sys.arena.Slice[u32](words)
    var writer := sys.Stdout()
    for i in 0..job.frames {
        phase := if job.frames == 1 { job.phase } else { Cast[f32](i) / Cast[f32](job.frames - 1) }
        s := MakeShot(job.width, job.height, phase)
        var enc := try dev.Encoder("frame")
        onerr enc.Abandon()
        var cp := enc.ComputePass("planet")
        cp.SetKernel(&k)
        var offsets: [0]u32 = []
        cp.SetBindGroup(0, &bg, &offsets)
        cp.SetImmediateTyped(&s)
        cp.DispatchFor(&k, job.width, job.height, 1)
        cp.End()
        try enc.Submit()
        try dev.ReadTyped(sys.io, &dst, 0, mut out[..])
        bytes := gpu.SliceBytes(out[..])
        if job.frames == 1 {
            img := image.Image(
                width: job.width,
                height: job.height,
                pixels: image.Pixels.Rgba8,
                data: bytes,
            )
            png := image.EncodePng(sys.arena, img) else return false
            fs.WriteAll(sys.io, job.path, png) else return false
        } else {
            writer.Bytes(bytes) else return false
        }
    }
    writer.Flush() else return false
    return true
}

export Main(sys: &System): gpu.Error!int {
    if sys.args.Len() == 2 && sys.args[1] == "--help" {
        _ = sys.Print("{h}", (h: Help)) else {}
        return 0
    }
    job := Parse(sys.args) else {
        _ = sys.PrintErr("{h}", (h: Help)) else {}
        return 2
    }
    var opt := gpu.DefaultDeviceOptions
    opt.backend = job.backend
    var dev := try gpu.Open(sys.heap, sys.io, opt)
    onerr dev.Abandon(sys.io)
    _ = sys.PrintErr("Genesis on {info}\n", (info: dev.Info())) else {}
    ok := if job.frames == 0 { try Play(sys, mut dev) } else { try Render(sys, mut dev, job) }
    leaks := dev.Close(sys.io)
    Assert(leaks.native == 0 && leaks.errors == 0)
    if !ok {
        _ = sys.PrintErr("Could not open the window or write frame output\n") else {}
        return 1
    }
    return 0
}
