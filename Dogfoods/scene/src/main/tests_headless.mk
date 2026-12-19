// Why: the real scene shaders and reference images must remain testable
// on a host without a driver, a display server or a shader compiler.
// What: offline GPU validation, exact PNG limits and comparison policy.
// How: use committed shader pairs, decode the five complete golden frames,
// and model comparison boundaries with a small synthetic readback.

import std.build
import std.gpu
import std.image
import geometry.raster
import src.shaders

// The OBJ reader pushes three-float positions through List. Verify that
// even a pair whose raw bits look like a double NaN survives that call.
test "headless scene preserves every vertex component through list growth" (sys: &System) {
    var points := List[raster.Vec3].New(sys.arena)
    var colors := List[raster.Vec4].New(sys.arena)
    for _ in "a\nb\nc\nd\ne".Lines() {
        x := f32.FromBits(0x00000001)
        y := f32.FromBits(0x7ff00000)
        z := f32.FromBits(0x80000000)
        points.Push(raster.V3(x, y, z)).Must()
        colors.Push(raster.V4(x, y, z, 1.0)).Must()
    }
    Assert(points.Len() == 5 && colors.Len() == 5)
    for i in 0..points.Len() {
        p := points[i]
        c := colors[i]
        Assert(p.x.Bits() == 0x00000001 && p.y.Bits() == 0x7ff00000 && p.z.Bits() == 0x80000000)
        Assert(c.x.Bits() == p.x.Bits() && c.y.Bits() == p.y.Bits() && c.z.Bits() == p.z.Bits() && c.w == 1.0)
    }
}

Refused(spirv: []u8, dxil: []u8, stage: gpu.Stage, entry: str, expected: gpu.Misuse): bool {
    gpu.CheckShader(shaders.CodeOf(spirv, dxil), stage, entry) else e {
        match e {
            gpu.Invalid(misuse, at: _) { return misuse == expected }
            _ { return false }
        }
    }
    return false
}

test "headless scene rejects mismatched stages in either shader container" (sys: &System) {
    Assert(shaders.VerifyAll(sys.arena).Must() == 10)
    vs := shaders.SceneVsSpv
    dx := shaders.SceneVsDxil
    // A SPIR-V-only build is legal. Supplying DXIL adds its own
    // validation, even if this machine has no D3D12 adapter.
    gpu.CheckShader(shaders.CodeOf(vs, dx[..0]), gpu.Stage.Vertex, "VsMain").Must()
    Assert(Refused(vs[..0], dx, gpu.Stage.Vertex, "VsMain", gpu.Misuse.MissingSpirv))
    Assert(Refused(vs, dx, gpu.Stage.Fragment, "VsMain", gpu.Misuse.StageMismatch))
    Assert(Refused(vs, dx, gpu.Stage.Vertex, "PsMain", gpu.Misuse.ShaderMismatch))
    Assert(Refused(vs, shaders.ScenePsDxil, gpu.Stage.Vertex, "VsMain", gpu.Misuse.StageMismatch))
    Assert(Refused(shaders.BlurCsSpv, dx, gpu.Stage.Compute, "CsMain", gpu.Misuse.StageMismatch))
}

test "headless scene rejects partial shader headers and short terminal words" {
    vs := shaders.SceneVsSpv
    dx := shaders.SceneVsDxil
    for len in 1..20 {
        Assert(Refused(vs[..len], dx, gpu.Stage.Vertex, "VsMain", gpu.Misuse.BadShader))
    }
    for len in 1..32 {
        Assert(Refused(vs, dx[..len], gpu.Stage.Vertex, "VsMain", gpu.Misuse.BadShader))
    }
    for cut in 1..4 {
        Assert(Refused(vs[..vs.Len() - cut], dx, gpu.Stage.Vertex, "VsMain", gpu.Misuse.BadShader))
        Assert(Refused(vs, dx[..dx.Len() - cut], gpu.Stage.Vertex, "VsMain", gpu.Misuse.BadShader))
    }
}

RefusedLimit(a: &Arena, png: []u8, lim: image.DecodeLimits): bool {
    _ = image.DecodePng(a, png, lim) else e {
        match e {
            image.TooLarge { return true }
            _ { return false }
        }
    }
    return false
}

const CubeGolden: []u8 = build.File("cases/golden/cube.png")
const ShadowGolden: []u8 = build.File("cases/golden/shadow.png")
const InstancedGolden: []u8 = build.File("cases/golden/instanced.png")
const MsaaGolden: []u8 = build.File("cases/golden/msaa.png")
const PostGolden: []u8 = build.File("cases/golden/post.png")

test "headless scene decodes all five goldens within the exact RGBA budget" (sys: &System) {
    var limits := image.DefaultDecodeLimits
    limits.max_width = 128
    limits.max_height = 128
    limits.max_bytes = 128 * 128 * 4
    for png in [CubeGolden, ShadowGolden, InstancedGolden, MsaaGolden, PostGolden] {
        var short := limits
        short.max_bytes -= 1
        Assert(RefusedLimit(sys.arena, png, short))
        short = limits
        short.max_width -= 1
        Assert(RefusedLimit(sys.arena, png, short))
        short = limits
        short.max_height -= 1
        Assert(RefusedLimit(sys.arena, png, short))
        frame := image.DecodePng(sys.arena, png, limits).Must()
        Assert(frame.width == 128 && frame.height == 128 && frame.pixels == image.Pixels.Rgba8)
        Assert(ImageHasContent(&frame))
        encoded := image.EncodePng(sys.arena, frame).Must()
        copy := image.DecodePng(sys.arena, encoded, limits).Must()
        diff := image.Compare(&frame, &copy, 0).Must()
        Assert(diff.max == 0 && diff.over == 0 && diff.isolated == 0 && diff.pixels == 16384)
    }
}

test "headless scene applies both comparison thresholds and rejects isolated pixels" {
    blank: [4000]u8 = [0; 4000]
    original := image.Image(width: 40, height: 25, pixels: image.Pixels.Rgba8, data: &blank)
    for count in [1, 2, 5, 6] {
        var samples := blank
        // The first and last channels sit exactly at the tolerance.
        // Only the spaced-out alpha deltas exceed it.
        samples[0] = 2
        samples[3999] = 2
        for i in 0..count {
            samples[i * 8 + 3] = 3
        }
        changed := image.Image(width: 40, height: 25, pixels: image.Pixels.Rgba8, data: &samples)
        diff := image.Compare(&original, &changed, 2).Must()
        Assert(diff.max == 3 && diff.over == count && diff.isolated == 0)
        Assert(WithinTolerance(diff, 1) == (count <= 1))
        Assert(WithinTolerance(diff, 4) == (count <= 5))
    }
    var cluster := blank
    for i in [0, 1, 40] {
        cluster[i * 4] = 255
    }
    corner := image.Image(width: 40, height: 25, pixels: image.Pixels.Rgba8, data: &cluster)
    diff := image.Compare(&original, &corner, 0).Must()
    Assert(diff.isolated == 1 && diff.over == 3)
    Assert(!WithinTolerance(diff, 4))
}
