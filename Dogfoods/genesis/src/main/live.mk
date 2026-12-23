// Why: a live preview should never copy rendered pixels back through the CPU.
// What: play the complete orbit in a resizable window.
// How: shade a single triangle covering the viewport using the same pixel function as Draw.

import std.gpu
import std.time
import std.window

const OrbitNanos: f32 = 36000000000.0
const SeekStep: f32 = 1.0 / 36.0

shader vertex Screen(id: gpu.VertexId): gpu.VertexOut[gpu.Vec2f] {
    x := if id.value == 1 { 3.0 } else { -1.0 }
    y := if id.value == 2 { 3.0 } else { -1.0 }
    return gpu.VertexOut[gpu.Vec2f](pos: gpu.V4(x, y, 0.0, 1.0), out: gpu.V2(x, y))
}

shader fragment Planet(coords: gpu.Vec2f, fc: gpu.FragCoord, shot: gpu.Immediate[Shot]): gpu.Vec4f {
    return Pixel(fc.xyzw.x, fc.xyzw.y, shot.Get())
}

Play(sys: &System, dev: mut gpu.Device): gpu.Error!bool {
    var wo := window.DefaultWindowOptions
    wo.width = 1280
    wo.height = 720
    wo.title = "Genesis  /  Mk GPU     Space pause     Left / Right seek     Esc exit"
    var win := window.Open(sys.io, wo) else return false
    defer win.Close()
    var opts := gpu.DefaultSwapchainOptions
    // Pixel already emits display colours.
    opts.format = gpu.TextureFormat.Bgra8Unorm
    var sc := try dev.NewSwapchain(sys.io, &win, opts)
    defer sc.Close(sys.io, dev)
    vs := gpu.ShaderOf(Screen)
    ps := gpu.ShaderOf(Planet)
    var empty: [0]&gpu.BindGroupLayout = []
    layout := try dev.NewPipelineLayout(&empty, Cast[int](ps.immediate_size), "shot")
    defer layout.Close(dev)
    vert := try dev.NewShaderFrom(&vs, "screen")
    defer vert.Close(dev)
    frag := try dev.NewShaderFrom(&ps, "planet")
    defer frag.Close(dev)
    targets := [gpu.ColorOf(opts.format)]
    var desc := gpu.DefaultRenderPipeline
    desc.targets = &targets
    pipeline := try dev.NewRenderPipeline(sys.io, &layout, &vert, some(&frag), desc)
    defer pipeline.Close(dev)
    var phase: f32 = 0.0
    var paused := false
    var prev := time.Now(sys.io)
    for !win.CloseRequested() {
        now := time.Now(sys.io)
        if !paused {
            phase = gpu.Fract(phase + Cast[f32](now.Since(prev).Nanos()) / OrbitNanos)
        }
        prev = now
        for ev := win.Poll() {
            match ev.kind {
                .Resized(width, height) { try dev.Resize(sys.io, mut sc, width, height) }
                .Key(key, layout: _, scancode: _, down, repeat, mods: _) {
                    if down {
                        match key {
                            .Escape { return true }
                            .Space { if !repeat { paused = !paused } }
                            .ArrowLeft { phase = gpu.Saturate(phase - SeekStep) }
                            .ArrowRight { phase = gpu.Saturate(phase + SeekStep) }
                            _ {}
                        }
                    }
                }
                _ {}
            }
        }
        if win.CloseRequested() { break }
        info := dev.SwapchainInfo(&sc)
        var wait := paused
        match try dev.Acquire(sys.io, mut sc) {
            .Ready(frame) {
                onerr frame.Abandon()
                s := MakeShot(info.width, info.height, phase)
                var enc := try dev.Encoder("live")
                onerr enc.Abandon()
                colors := [gpu.ColorAttachment(
                    target: frame.View(),
                    resolve: none,
                    load: gpu.Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
                    store: gpu.Store.Store,
                )]
                pass_desc := gpu.PassDesc(colors: colors[..], depth: none, label: "orbit")
                var pass := enc.RenderPass(&pass_desc)
                pass.SetPipeline(&pipeline)
                pass.SetImmediateTyped(&s)
                pass.Draw(3, 1, 0, 0)
                pass.End()
                try enc.Submit()
                _ = try dev.Present(sys.io, frame)
            }
            .Outdated {
                (width: w, height: h) := win.Size()
                try dev.Resize(sys.io, mut sc, w, h)
                continue
            }
            .Hidden { wait = true }
        }
        if wait {
            win.Wait(sys.io) else return false
            prev = time.Now(sys.io)
        }
    }
    return true
}
