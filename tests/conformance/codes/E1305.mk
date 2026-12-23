// verdict: reject E1305
import std.gpu

shader compute(64, 1, 1) BadBarrier(ctx: gpu.ComputeCtx, lidx: gpu.LocalIndex) {
    if lidx.value < 32 {
        ctx.WorkgroupBarrier() // <- E1305
    }
}
