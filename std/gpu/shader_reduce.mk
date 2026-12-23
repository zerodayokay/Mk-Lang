// Why: workgroup reductions are a core GPU building block and easy to get
// wrong across varying subgroup widths (4..128), non-power-of-two workgroups,
// and partial waves.
//
// What: portable workgroup-only tree reductions (WorkgroupReduceAddF32,
// WorkgroupReduceMaxF32, WorkgroupReduceMinF32, WorkgroupReduceAddU32,
// WorkgroupReduceMaxU32) and multi-stage wave-accelerated reductions
// (WaveReduceAddF32, WaveReduceAddU32, WaveReduceMaxF32) that never derive
// subgroup identity by dividing local_idx by wave width.
//
// How: WorkgroupReduce* works for any N >= 1 (including non-power-of-two) by
// folding `[rem .. active)` into `[0 .. half)` under uniform WorkgroupBarrier
// steps. WaveReduce* reduces per wave via WaveCtx arithmetic, publishes each
// wave's partial using genuine hardware SubgroupId/NumSubgroups in uniform
// batches of `MaxWaves`, and reduces each batch safely regardless of subgroup
// width, partial waves, or whether NumSubgroups exceeds MaxWaves.

/// Portable workgroup sum reduction for any workgroup size N >= 1 (power-of-two
/// or non-power-of-two). Requires zero subgroup features. Returns the full
/// workgroup sum to all invocations.
export gpu WorkgroupReduceAddF32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]f32],
    local_idx: u32,
    val: f32,
): f32 {
    shared.SetAt(local_idx, val)
    ctx.WorkgroupBarrier()
    var active: u32 = Trunc[u32](N)
    for active > 1 {
        half := active >> 1
        rem := active - half
        if local_idx < half {
            a := shared.GetAt[f32](local_idx)
            b := shared.GetAt[f32](local_idx + rem)
            shared.SetAt(local_idx, a + b)
        }
        ctx.WorkgroupBarrier()
        active = rem
    }
    res := shared.GetAt[f32](0)
    ctx.WorkgroupBarrier()
    return res
}

/// Portable workgroup maximum reduction for any workgroup size N >= 1.
export gpu WorkgroupReduceMaxF32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]f32],
    local_idx: u32,
    val: f32,
): f32 {
    shared.SetAt(local_idx, val)
    ctx.WorkgroupBarrier()
    var active: u32 = Trunc[u32](N)
    for active > 1 {
        half := active >> 1
        rem := active - half
        if local_idx < half {
            a := shared.GetAt[f32](local_idx)
            b := shared.GetAt[f32](local_idx + rem)
            shared.SetAt(local_idx, Max(a, b))
        }
        ctx.WorkgroupBarrier()
        active = rem
    }
    res := shared.GetAt[f32](0)
    ctx.WorkgroupBarrier()
    return res
}

/// Portable workgroup minimum reduction for any workgroup size N >= 1.
export gpu WorkgroupReduceMinF32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]f32],
    local_idx: u32,
    val: f32,
): f32 {
    shared.SetAt(local_idx, val)
    ctx.WorkgroupBarrier()
    var active: u32 = Trunc[u32](N)
    for active > 1 {
        half := active >> 1
        rem := active - half
        if local_idx < half {
            a := shared.GetAt[f32](local_idx)
            b := shared.GetAt[f32](local_idx + rem)
            shared.SetAt(local_idx, Min(a, b))
        }
        ctx.WorkgroupBarrier()
        active = rem
    }
    res := shared.GetAt[f32](0)
    ctx.WorkgroupBarrier()
    return res
}

/// Portable workgroup u32 sum reduction for any workgroup size N >= 1.
export gpu WorkgroupReduceAddU32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]u32],
    local_idx: u32,
    val: u32,
): u32 {
    shared.SetAt(local_idx, val)
    ctx.WorkgroupBarrier()
    var active: u32 = Trunc[u32](N)
    for active > 1 {
        half := active >> 1
        rem := active - half
        if local_idx < half {
            a := shared.GetAt[u32](local_idx)
            b := shared.GetAt[u32](local_idx + rem)
            shared.SetAt(local_idx, a +% b)
        }
        ctx.WorkgroupBarrier()
        active = rem
    }
    res := shared.GetAt[u32](0)
    ctx.WorkgroupBarrier()
    return res
}

/// Portable workgroup u32 maximum reduction for any workgroup size N >= 1.
export gpu WorkgroupReduceMaxU32[const N: int](
    ctx: ComputeCtx,
    shared: mut Workgroup[[N]u32],
    local_idx: u32,
    val: u32,
): u32 {
    shared.SetAt(local_idx, val)
    ctx.WorkgroupBarrier()
    var active: u32 = Trunc[u32](N)
    for active > 1 {
        half := active >> 1
        rem := active - half
        if local_idx < half {
            a := shared.GetAt[u32](local_idx)
            b := shared.GetAt[u32](local_idx + rem)
            shared.SetAt(local_idx, MaxU32(a, b))
        }
        ctx.WorkgroupBarrier()
        active = rem
    }
    res := shared.GetAt[u32](0)
    ctx.WorkgroupBarrier()
    return res
}

/// Portable multi-stage wave-accelerated workgroup f32 sum reduction.
///
/// Uses genuine `WaveCtx.SubgroupId()` and `WaveCtx.NumSubgroups()` rather than
/// dividing `local_idx` by wave width. Handles varying subgroup widths (4..128),
/// partial waves, non-power-of-two workgroup sizes, and even workgroups whose
/// wave count exceeds `MaxWaves` (reducing in uniform batches of `MaxWaves`).
/// Requires `Feature.SubgroupBasic` and `Feature.SubgroupArithmetic`.
export gpu WaveReduceAddF32[const MaxWaves: int](
    ctx: ComputeCtx,
    wave: WaveCtx,
    partials: mut Workgroup[[MaxWaves]f32],
    local_idx: u32,
    val: f32,
): f32 {
    wave_sum := wave.AddF32(val)
    sg_id := wave.SubgroupId()
    n_waves := wave.NumSubgroups()
    cap_u: u32 = Trunc[u32](MaxWaves)
    var total: f32 = 0.0
    var base: u32 = 0
    for base < n_waves {
        count := MinU32(n_waves - base, cap_u)
        if wave.IsFirst() && sg_id >= base && sg_id < base + count {
            partials.SetAt(sg_id - base, wave_sum)
        }
        ctx.WorkgroupBarrier()
        var active := count
        for active > 1 {
            half := active >> 1
            rem := active - half
            if local_idx < half {
                a := partials.GetAt[f32](local_idx)
                b := partials.GetAt[f32](local_idx + rem)
                partials.SetAt(local_idx, a + b)
            }
            ctx.WorkgroupBarrier()
            active = rem
        }
        total = total + partials.GetAt[f32](0)
        ctx.WorkgroupBarrier()
        base = base + cap_u
    }
    return total
}

/// Portable multi-stage wave-accelerated workgroup u32 sum reduction.
export gpu WaveReduceAddU32[const MaxWaves: int](
    ctx: ComputeCtx,
    wave: WaveCtx,
    partials: mut Workgroup[[MaxWaves]u32],
    local_idx: u32,
    val: u32,
): u32 {
    wave_sum := wave.AddU32(val)
    sg_id := wave.SubgroupId()
    n_waves := wave.NumSubgroups()
    cap_u: u32 = Trunc[u32](MaxWaves)
    var total: u32 = 0
    var base: u32 = 0
    for base < n_waves {
        count := MinU32(n_waves - base, cap_u)
        if wave.IsFirst() && sg_id >= base && sg_id < base + count {
            partials.SetAt(sg_id - base, wave_sum)
        }
        ctx.WorkgroupBarrier()
        var active := count
        for active > 1 {
            half := active >> 1
            rem := active - half
            if local_idx < half {
                a := partials.GetAt[u32](local_idx)
                b := partials.GetAt[u32](local_idx + rem)
                partials.SetAt(local_idx, a +% b)
            }
            ctx.WorkgroupBarrier()
            active = rem
        }
        total = total +% partials.GetAt[u32](0)
        ctx.WorkgroupBarrier()
        base = base + cap_u
    }
    return total
}

/// Portable multi-stage wave-accelerated workgroup f32 maximum reduction.
export gpu WaveReduceMaxF32[const MaxWaves: int](
    ctx: ComputeCtx,
    wave: WaveCtx,
    partials: mut Workgroup[[MaxWaves]f32],
    local_idx: u32,
    val: f32,
): f32 {
    wave_max := wave.MaxF32(val)
    sg_id := wave.SubgroupId()
    n_waves := wave.NumSubgroups()
    cap_u: u32 = Trunc[u32](MaxWaves)
    var best := wave_max
    var first := true
    var base: u32 = 0
    for base < n_waves {
        count := MinU32(n_waves - base, cap_u)
        if wave.IsFirst() && sg_id >= base && sg_id < base + count {
            partials.SetAt(sg_id - base, wave_max)
        }
        ctx.WorkgroupBarrier()
        var active := count
        for active > 1 {
            half := active >> 1
            rem := active - half
            if local_idx < half {
                a := partials.GetAt[f32](local_idx)
                b := partials.GetAt[f32](local_idx + rem)
                partials.SetAt(local_idx, Max(a, b))
            }
            ctx.WorkgroupBarrier()
            active = rem
        }
        if first {
            best = partials.GetAt[f32](0)
            first = false
        } else {
            best = Max(best, partials.GetAt[f32](0))
        }
        ctx.WorkgroupBarrier()
        base = base + cap_u
    }
    return best
}
