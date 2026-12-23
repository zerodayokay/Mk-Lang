// Why: Direct3D 12 inline RayQuery (DXR Tier 1.1) must match portable Vulkan
// semantics for native Mk RayQuery shaders, BLAS updates, multi-frame updates,
// acceleration structure memory accounting, and WARP refusal, all under
// DebugMode.Strict with zero D3D12 Debug Layer errors and zero leaks.
//
// What: dedicated D3D12 RayQuery tests covering:
// 1. WARP software adapter reporting ray_query = false and refusing Open with
//    Missing(Feature.RayQuery).
// 2. Native Mk RayQuery TraceNearest, TraceAny, object_to_world /
//    world_to_object round-trip, barycentrics, front-face, multi-geometry IDs,
//    and low-level TraceInline candidate inspection loop on D3D12 hardware.
// 3. GPU-driven vertex animation -> UpdateBottomLevel / BuildBottomLevel ->
//    BuildTopLevel -> native Mk RayQuery across same-stream and multi-frame
//    updates with memory accounting and zero leaks under DebugMode.Strict.
//
// How: selects D3D12 hardware adapters with ray_query when MK_GPU_ADAPTER=d3d12
// (and verifies WARP on Windows) using OpenStrict and AssertCleanLeaks.

struct DxRqOut {
    found: u32
    any_hit: u32
    custom_id: u32
    inst_idx: u32
    geom_idx: u32
    prim_idx: u32
    front: u32
    cand_count: u32
    t: f32
    bary_u: f32
    bary_v: f32
    rt_err: f32
    tx: f32
    ty: f32
    tz: f32
    pad: f32
}

struct DxRqShiftImm {
    dx: f32
    dy: f32
    dz: f32
    count: u32
}

shader compute(64, 1, 1) DxRqTraceCs(
    gid: GlobalId,
    scene: AccelStruct[0, 0],
    rays: Storage[0, 1, RayDesc],
    outs: StorageMut[0, 2, DxRqOut],
) {
    i := gid.X()
    if i >= rays.Len() {
        return
    }
    ray := rays[i]
    hit := scene.TraceNearest(ray, 0xFF, RayFlagNone)
    any := scene.TraceAny(ray, 0xFF, RayFlagNone)
    if hit.found {
        tr := hit.object_to_world.Translation()
        // Verify world_to_object is the inverse of object_to_world on a probe point.
        probe := V3(1.0, 2.0, 0.5)
        wpt := hit.object_to_world.MulPoint(probe)
        back := hit.world_to_object.MulPoint(wpt)
        diff := back.Sub(probe)
        err := Abs(diff.x) + Abs(diff.y) + Abs(diff.z)
        outs[i] = DxRqOut(
            found: 1,
            any_hit: if any { 1 } else { 0 },
            custom_id: hit.instance,
            inst_idx: hit.instance_index,
            geom_idx: hit.geometry,
            prim_idx: hit.primitive,
            front: if hit.front_face { 1 } else { 0 },
            cand_count: 0,
            t: hit.t,
            bary_u: hit.barycentrics.x,
            bary_v: hit.barycentrics.y,
            rt_err: err,
            tx: tr.x,
            ty: tr.y,
            tz: tr.z,
            pad: 0.0,
        )
    } else {
        outs[i] = DxRqOut(
            found: 0,
            any_hit: if any { 1 } else { 0 },
            custom_id: 0,
            inst_idx: 0,
            geom_idx: 0,
            prim_idx: 0,
            front: 0,
            cand_count: 0,
            t: 0.0,
            bary_u: 0.0,
            bary_v: 0.0,
            rt_err: 0.0,
            tx: 0.0,
            ty: 0.0,
            tz: 0.0,
            pad: 0.0,
        )
    }
}

shader compute(64, 1, 1) DxRqCandidateCs(
    gid: GlobalId,
    scene: AccelStruct[0, 0],
    rays: Storage[0, 1, RayDesc],
    outs: StorageMut[0, 2, DxRqOut],
) {
    i := gid.X()
    if i >= rays.Len() {
        return
    }
    ray := rays[i]
    var q := RayQuery.TraceInline(scene, RayFlagNoOpaque, 0xFF, ray)
    var seen: u32 = 0
    var picked_inst: u32 = 0
    var picked_geom: u32 = 0
    var picked_prim: u32 = 0
    var picked_front: u32 = 0
    var picked_err: f32 = 0.0
    var picked_t: f32 = 0.0
    var picked_u: f32 = 0.0
    var picked_v: f32 = 0.0
    for q.Proceed() {
        if q.CandidateHit() {
            seen = seen + 1
            // Reject closer instance 0x1001 and confirm only instance 0x2002.
            if q.CandidateInstance() == 0x2002 {
                picked_inst = q.CandidateInstanceIndex()
                picked_geom = q.CandidateGeometry()
                picked_prim = q.CandidatePrimitive()
                picked_front = if q.CandidateFrontFace() { 1 } else { 0 }
                picked_t = q.CandidateT()
                cb := q.CandidateBarycentrics()
                picked_u = cb.x
                picked_v = cb.y
                probe := V3(0.5, 1.5, -0.25)
                wpt := q.CandidateObjectToWorld().MulPoint(probe)
                back := q.CandidateWorldToObject().MulPoint(wpt)
                diff := back.Sub(probe)
                picked_err = Abs(diff.x) + Abs(diff.y) + Abs(diff.z)
                q.ConfirmTriangle()
            }
        }
    }
    hit := q.Committed()
    if hit.found {
        tr := hit.object_to_world.Translation()
        outs[i] = DxRqOut(
            found: 1,
            any_hit: 1,
            custom_id: hit.instance,
            inst_idx: picked_inst,
            geom_idx: picked_geom,
            prim_idx: picked_prim,
            front: picked_front,
            cand_count: seen,
            t: picked_t,
            bary_u: picked_u,
            bary_v: picked_v,
            rt_err: picked_err,
            tx: tr.x,
            ty: tr.y,
            tz: tr.z,
            pad: 0.0,
        )
    } else {
        outs[i] = DxRqOut(
            found: 0,
            any_hit: 0,
            custom_id: 0,
            inst_idx: 0,
            geom_idx: 0,
            prim_idx: 0,
            front: 0,
            cand_count: seen,
            t: 0.0,
            bary_u: 0.0,
            bary_v: 0.0,
            rt_err: 0.0,
            tx: 0.0,
            ty: 0.0,
            tz: 0.0,
            pad: 0.0,
        )
    }
}

shader compute(64, 1, 1) DxRqShiftVertsCs(
    gid: GlobalId,
    verts: StorageMut[0, 0, f32],
    imm: Immediate[DxRqShiftImm],
) {
    i := gid.X()
    p := imm.Get()
    if i >= p.count {
        return
    }
    base := i * 3
    verts[base] = verts[base] + p.dx
    verts[base + 1] = verts[base + 1] + p.dy
    verts[base + 2] = verts[base + 2] + p.dz
}

DxRayHardwareAdapters(sys: &System): List[AdapterInfo] from sys.arena {
    var out := List[AdapterInfo].New(sys.arena)
    kind := ActiveAdapterKind(sys.arena, sys.io) else { "" }
    if !kind.Eq(&"d3d12") {
        return out
    }
    all := Adapters(sys.arena, sys.io, Backend.D3d12) else { List[AdapterInfo].New(sys.arena) }
    for i in 0..all.Len() {
        if all[i].kind != AdapterKind.Software && all[i].features.ray_query {
            out.Push(all[i]) else {}
        }
    }
    return out
}

test "dx rayquery: WARP reports ray_query false and refuses Open with Missing(RayQuery)" (sys: &System) {
    if Target.os != Os.Windows {
        return
    }
    all := try Adapters(sys.arena, sys.io, Backend.D3d12)
    var saw_warp := false
    for i in 0..all.Len() {
        if all[i].kind == AdapterKind.Software {
            saw_warp = true
            Assert(!all[i].features.ray_query)
        }
    }
    Assert(saw_warp)

    var o := DefaultDeviceOptions
    o.backend = Backend.D3d12
    o.software = true
    o.debug = DebugMode.Strict
    o.features.ray_query = true
    opened := Open(sys.heap, sys.io, o) else e {
        CheckMissingRays(e)
        return
    }
    _ = opened.Close(sys.io)
    Assert(false)
}

test "dx rayquery: TraceNearest, TraceAny, transforms, and candidate loop under DebugMode.Strict" (sys: &System) {
    adapters := DxRayHardwareAdapters(sys)
    if adapters.Len() == 0 {
        return
    }
    cs_tr := ShaderOf(DxRqTraceCs)
    cs_cand := ShaderOf(DxRqCandidateCs)
    Assert(cs_tr.uses_ray_query && cs_tr.RequiredFeatures().ray_query)
    Assert(cs_cand.uses_ray_query && cs_cand.RequiredFeatures().ray_query)

    for ai in 0..adapters.Len() {
        var dev := try OpenStrict(sys, sys.heap, adapters[ai].id, RayFeatures())
        defer AssertCleanLeaks(sys, dev)
        Assert(dev.Backend() == Backend.D3d12)
        Assert(dev.Info().features.ray_query && dev.Features().ray_query)

        vis_cs := Visibility(vertex: false, fragment: false, compute: true)
        bgl := try dev.NewBindGroupLayoutFrom(&cs_tr, 0, vis_cs, "dxrq_bgl")
        defer bgl.Close(mut dev)
        k_tr := try dev.NewKernel(sys.io, &cs_tr, &[&bgl], "dxrq_tr")
        defer k_tr.Close(mut dev)
        k_cand := try dev.NewKernel(sys.io, &cs_cand, &[&bgl], "dxrq_cand")
        defer k_cand.Close(mut dev)

        // Two geometries in one BLAS: geom 0 = FlatTriangle at x=[0,4], geom 1 shifted +10 in x.
        mesh0 := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
        defer mesh0.Close(mut dev)
        tri1: [9]f32 = [10.0, 0.0, 0.0, 14.0, 0.0, 0.0, 10.0, 4.0, 0.0]
        mesh1 := try TestMesh.New(mut dev, &tri1, &OneFace)
        defer mesh1.Close(mut dev)

        counts := [mesh0.Counts(), mesh1.Counts()]
        var bd := DefaultBottomLevelDesc
        bd.geometries = &counts
        bd.label = "dxrq_blas"
        bsizes := try dev.BottomLevelSizes(bd)
        Assert(bsizes.result > 0 && bsizes.result % 256 == 0)
        Assert(bsizes.build_scratch > 0 && bsizes.build_scratch % 256 == 0)
        Assert(bsizes.update_scratch == 0)

        var td := DefaultTopLevelDesc
        td.max_instances = 3
        td.label = "dxrq_tlas"
        tsizes := try dev.TopLevelSizes(td)
        Assert(tsizes.result > 0 && tsizes.result % 256 == 0)

        scratch_sz := if bsizes.build_scratch > tsizes.build_scratch {
            bsizes.build_scratch
        } else {
            tsizes.build_scratch
        }
        scratch := try NewScratch(mut dev, scratch_sz)
        defer scratch.Close(mut dev)

        mem_before := dev.Memory().local.used
        bottom := try dev.NewBottomLevel(bd)
        defer bottom.Close(mut dev)
        top := try dev.NewTopLevel(td)
        defer top.Close(mut dev)
        Assert(dev.Memory().local.used >= mem_before + bsizes.result + tsizes.result)

        // Instance 0 (0x1001): z=+2.0 (closer from above)
        // Instance 1 (0x2002): scaled x*2, y*0.5, z=0.0 at x=+0.0 (farther from above)
        // Instance 2 (0x3003): translated (20, 5, -1) with scale (2, 2, 1)
        xform0: [12]f32 = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 2.0]
        xform1: [12]f32 = [2.0, 0.0, 0.0, 0.0, 0.0, 0.5, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0]
        xform2: [12]f32 = [2.0, 0.0, 0.0, 20.0, 0.0, 2.0, 0.0, 5.0, 0.0, 0.0, 1.0, -1.0]

        rays := [
            // Ray 0: down at (1, 1) -> hits inst 0 (z=2, t=3) in TraceNearest; skips inst 0 and hits inst 1 (z=0, t=5, u=0.125, v=0.5) in CandidateCs!
            RayDesc(origin: V3(1.0, 1.0, 5.0), t_min: 0.001, direction: V3(0.0, 0.0, -1.0), t_max: 100.0),
            // Ray 1: from below at (1, 1, -4) -> hits inst 1 back-face at z=0 (t=4, front=0)
            RayDesc(origin: V3(1.0, 1.0, -4.0), t_min: 0.001, direction: V3(0.0, 0.0, 1.0), t_max: 100.0),
            // Ray 2: hits inst 2 geom 1 (world x = 20 + 2*11 = 42, y = 5 + 2*2 = 9, z = -1 -> t=6)
            RayDesc(origin: V3(42.0, 9.0, 5.0), t_min: 0.001, direction: V3(0.0, 0.0, -1.0), t_max: 100.0),
            // Ray 3: miss
            RayDesc(origin: V3(-50.0, -50.0, 5.0), t_min: 0.001, direction: V3(0.0, 0.0, -1.0), t_max: 100.0),
        ]
        var su := NoBufferUsage
        su.storage = true
        su.copy_src = true
        su.copy_dst = true
        b_rays := try dev.UploadTyped(&rays, su, "dxrq_rays")
        defer b_rays.Close(mut dev)
        b_o1 := try dev.NewTypedBuffer[DxRqOut](4, su, "dxrq_o1")
        defer b_o1.Close(mut dev)
        b_o2 := try dev.NewTypedBuffer[DxRqOut](4, su, "dxrq_o2")
        defer b_o2.Close(mut dev)

        bg1 := try dev.NewBindGroup(&bgl, &[
            BindEntry(binding: 0, bound: Bound.TopLevel(t: &top)),
            BindEntry(binding: 1, bound: b_rays.Bound()),
            BindEntry(binding: 2, bound: b_o1.Bound()),
        ], "dxrq_bg1")
        defer bg1.Close(mut dev)
        bg2 := try dev.NewBindGroup(&bgl, &[
            BindEntry(binding: 0, bound: Bound.TopLevel(t: &top)),
            BindEntry(binding: 1, bound: b_rays.Bound()),
            BindEntry(binding: 2, bound: b_o2.Bound()),
        ], "dxrq_bg2")
        defer bg2.Close(mut dev)

        var no_dyn: [0]u32 = []
        {
            var enc := try dev.Encoder("dxrq_enc")
            onerr enc.Abandon()
            try enc.BuildBottomLevel(&bottom, &[mesh0.Geometry(), mesh1.Geometry()], &scratch, 0)
            placed := [
                Instance(transform: xform0, index: 0x1001, mask: 0xFF, bottom: &bottom),
                Instance(transform: xform1, index: 0x2002, mask: 0xFF, bottom: &bottom),
                Instance(transform: xform2, index: 0x3003, mask: 0xFF, bottom: &bottom),
            ]
            try enc.BuildTopLevel(&top, &placed, &scratch, 0)
            {
                var cp := enc.ComputePass("dxrq_trace")
                cp.SetKernel(&k_tr)
                cp.SetBindGroup(0, &bg1, &no_dyn)
                cp.Dispatch(1, 1, 1)
                cp.End()
            }
            {
                var cp := enc.ComputePass("dxrq_cand")
                cp.SetKernel(&k_cand)
                cp.SetBindGroup(0, &bg2, &no_dyn)
                cp.Dispatch(1, 1, 1)
                cp.End()
            }
            try enc.Submit()
        }

        var o1: [4]DxRqOut = [Zero[DxRqOut](); 4]
        try dev.ReadTyped(sys.io, &b_o1, 0, mut o1[..])
        // Ray 0: nearest hit is instance 0 (0x1001, z=2 -> t=3, front=1, bary=(0.25, 0.25)).
        Assert(o1[0].found == 1 && o1[0].any_hit == 1)
        Assert(o1[0].custom_id == 0x1001 && o1[0].inst_idx == 0 && o1[0].geom_idx == 0 && o1[0].prim_idx == 0)
        Assert(o1[0].front == 1 && Abs(o1[0].t - 3.0) < 0.01)
        Assert(Abs(o1[0].bary_u - 0.25) < 0.01 && Abs(o1[0].bary_v - 0.25) < 0.01)
        Assert(o1[0].rt_err < 1e-4 && Abs(o1[0].tz - 2.0) < 0.01)
        // Ray 1: from below hits instance 1 (0x2002, z=0 -> t=4, back-face front=0).
        Assert(o1[1].found == 1 && o1[1].any_hit == 1)
        Assert(o1[1].custom_id == 0x2002 && o1[1].inst_idx == 1 && o1[1].front == 0)
        Assert(Abs(o1[1].t - 4.0) < 0.01 && o1[1].rt_err < 1e-4)
        // Ray 2: hits instance 2, geometry 1 at (42, 9, -1) -> object (11, 2, 0) => bary (0.25, 0.5), t=6.
        Assert(o1[2].found == 1 && o1[2].any_hit == 1)
        Assert(o1[2].custom_id == 0x3003 && o1[2].inst_idx == 2 && o1[2].geom_idx == 1 && o1[2].prim_idx == 0)
        Assert(o1[2].front == 1 && Abs(o1[2].t - 6.0) < 0.01)
        Assert(Abs(o1[2].bary_u - 0.25) < 0.01 && Abs(o1[2].bary_v - 0.5) < 0.01)
        Assert(o1[2].rt_err < 1e-4 && Abs(o1[2].tx - 20.0) < 0.01 && Abs(o1[2].ty - 5.0) < 0.01 && Abs(o1[2].tz - (-1.0)) < 0.01)
        // Ray 3: miss.
        Assert(o1[3].found == 0 && o1[3].any_hit == 0)

        var o2: [4]DxRqOut = [Zero[DxRqOut](); 4]
        try dev.ReadTyped(sys.io, &b_o2, 0, mut o2[..])
        // Candidate loop rejects 0x1001 and commits 0x2002 (scaled 2x in X, 0.5x in Y: (1,1) -> object (0.5, 2.0) => bary (0.125, 0.5)).
        Assert(o2[0].found == 1 && o2[0].cand_count >= 2 && o2[0].custom_id == 0x2002 && o2[0].inst_idx == 1)
        Assert(o2[0].front == 1 && Abs(o2[0].t - 5.0) < 0.01)
        Assert(Abs(o2[0].bary_u - 0.125) < 0.01 && Abs(o2[0].bary_v - 0.5) < 0.01 && o2[0].rt_err < 1e-4)
        // Ray 2 hits only 0x3003 -> rejected by candidate loop -> committed miss with cand_count == 1!
        Assert(o2[2].found == 0 && o2[2].cand_count == 1)
        // Ray 3 misses completely -> cand_count == 0.
        Assert(o2[3].found == 0 && o2[3].cand_count == 0)
    }
}

test "dx rayquery: BLAS update and multi-frame native RayQuery under DebugMode.Strict" (sys: &System) {
    adapters := DxRayHardwareAdapters(sys)
    if adapters.Len() == 0 {
        return
    }
    cs_tr := ShaderOf(DxRqTraceCs)
    cs_sh := ShaderOf(DxRqShiftVertsCs)

    for ai in 0..adapters.Len() {
        var dev := try OpenStrict(sys, sys.heap, adapters[ai].id, RayFeatures())
        defer AssertCleanLeaks(sys, dev)

        vis_cs := Visibility(vertex: false, fragment: false, compute: true)
        bgl_tr := try dev.NewBindGroupLayoutFrom(&cs_tr, 0, vis_cs, "dxrq_mf_bgl_tr")
        defer bgl_tr.Close(mut dev)
        k_tr := try dev.NewKernel(sys.io, &cs_tr, &[&bgl_tr], "dxrq_mf_k_tr")
        defer k_tr.Close(mut dev)

        bgl_sh := try dev.NewBindGroupLayoutFrom(&cs_sh, 0, vis_cs, "dxrq_mf_bgl_sh")
        defer bgl_sh.Close(mut dev)
        k_sh := try dev.NewKernel(sys.io, &cs_sh, &[&bgl_sh], "dxrq_mf_k_sh")
        defer k_sh.Close(mut dev)

        mesh := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
        defer mesh.Close(mut dev)
        scratch := try NewScratch(mut dev, 262144)
        defer scratch.Close(mut dev)

        rays := [
            RayDesc(origin: V3(1.0, 2.0, 20.0), t_min: 0.001, direction: V3(0.0, 0.0, -1.0), t_max: 100.0),
        ]
        var su := NoBufferUsage
        su.storage = true
        su.copy_src = true
        su.copy_dst = true
        b_rays := try dev.UploadTyped(&rays, su, "dxrq_mf_rays")
        defer b_rays.Close(mut dev)
        b_out := try dev.NewTypedBuffer[DxRqOut](1, su, "dxrq_mf_out")
        defer b_out.Close(mut dev)

        bg_sh := try dev.NewBindGroup(&bgl_sh, &[
            BindEntry(binding: 0, bound: Bound.Buffer(b: &mesh.vb, offset: 0, size: mesh.vertices * 12)),
        ], "dxrq_mf_bg_sh")
        defer bg_sh.Close(mut dev)

        try dev.WaitIdle(sys.io)
        base_live := LiveNative(&dev)
        base_mem := dev.Memory().local.used

        bottom := try NewTestBottom(mut dev, &[mesh.Counts()], true)
        onerr bottom.Close(mut dev)
        top := try NewTestTop(mut dev, 1)
        onerr top.Close(mut dev)
        bg_tr := try dev.NewBindGroup(&bgl_tr, &[
            BindEntry(binding: 0, bound: Bound.TopLevel(t: &top)),
            BindEntry(binding: 1, bound: b_rays.Bound()),
            BindEntry(binding: 2, bound: b_out.Bound()),
        ], "dxrq_mf_bg_tr")
        onerr bg_tr.Close(mut dev)
        Assert(LiveNative(&dev) > base_live)
        Assert(dev.Memory().local.used > base_mem)

        var no_dyn: [0]u32 = []
        // Frame 0 builds initial BLAS at z=0; frames 1..15 move z by +0.5 each frame,
        // alternating UpdateBottomLevel and periodic BuildBottomLevel!
        for frame in 0..16 {
            var enc := try dev.Encoder("dxrq_mf_frame")
            onerr enc.Abandon()
            if frame > 0 {
                shift := DxRqShiftImm(dx: 0.0, dy: 0.0, dz: 0.5, count: 3)
                var cp := enc.ComputePass("dxrq_shift")
                cp.SetKernel(&k_sh)
                cp.SetBindGroup(0, &bg_sh, &no_dyn)
                cp.SetImmediates(0, BytesOf(&shift))
                cp.Dispatch(1, 1, 1)
                cp.End()
            }
            if frame == 0 || frame % 5 == 0 {
                try enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &scratch, 0)
            } else {
                try enc.UpdateBottomLevel(&bottom, &[mesh.Geometry()], &scratch, 0)
            }
            placed := [Instance(
                transform: IdentityPlacement,
                index: Cast[u32](100 + frame),
                mask: 0xFF,
                bottom: &bottom,
            )]
            try enc.BuildTopLevel(&top, &placed, &scratch, 0)
            {
                var cp := enc.ComputePass("dxrq_trace")
                cp.SetKernel(&k_tr)
                cp.SetBindGroup(0, &bg_tr, &no_dyn)
                cp.Dispatch(1, 1, 1)
                cp.End()
            }
            try enc.Submit()

            var got: [1]DxRqOut = [Zero[DxRqOut](); 1]
            try dev.ReadTyped(sys.io, &b_out, 0, mut got[..])
            want_t := 20.0 - Cast[f32](frame) * 0.5
            Assert(got[0].found == 1 && got[0].any_hit == 1 && got[0].front == 1)
            Assert(got[0].custom_id == Cast[u32](100 + frame))
            Assert(Abs(got[0].t - want_t) < 0.01)
            Assert(Abs(got[0].bary_u - 0.25) < 0.01 && Abs(got[0].bary_v - 0.5) < 0.01)
        }

        bg_tr.Close(mut dev)
        top.Close(mut dev)
        bottom.Close(mut dev)
        try dev.WaitIdle(sys.io)
        Assert(LiveNative(&dev) == base_live)
        Assert(dev.Memory().local.used == base_mem)
    }
}

test "dx rayquery: repeated >4 MiB BuildTopLevel + Abandon reuses staging buffer without leaking" (sys: &System) {
    adapters := DxRayHardwareAdapters(sys)
    if adapters.Len() == 0 {
        return
    }
    var dev := try OpenStrict(sys, sys.heap, adapters[0].id, RayFeatures())
    defer AssertCleanLeaks(sys, dev)

    mesh := try TestMesh.New(mut dev, &FlatTriangle, &OneFace)
    defer mesh.Close(mut dev)
    bottom := try NewTestBottom(mut dev, &[mesh.Counts()], false)
    defer bottom.Close(mut dev)

    // 70,000 instances * 64 bytes = 4,480,000 bytes (> 4 MiB UploadChunkBytes),
    // forcing StageInstances onto the pooled 8 MiB StagingBuf path.
    many_instances := 70000
    var td := DefaultTopLevelDesc
    td.max_instances = many_instances
    td.label = "dxrq_ab_top"
    tsizes := try dev.TopLevelSizes(td)
    bsizes := try dev.BottomLevelSizes(BottomLevelDesc(
        geometries: &[mesh.Counts()],
        prefer: BuildPreference.FastTrace,
        updatable: false,
        label: "dxrq_ab_bot",
        sealed: 0,
    ))
    scratch_sz := if tsizes.build_scratch > bsizes.build_scratch {
        tsizes.build_scratch
    } else {
        bsizes.build_scratch
    }
    scratch := try NewScratch(mut dev, scratch_sz)
    defer scratch.Close(mut dev)
    top := try dev.NewTopLevel(td)
    defer top.Close(mut dev)

    {
        var enc := try dev.Encoder("dxrq_ab_init")
        onerr enc.Abandon()
        try enc.BuildBottomLevel(&bottom, &[mesh.Geometry()], &scratch, 0)
        try enc.Submit()
    }
    try dev.WaitIdle(sys.io)

    {
        var ar := try Arena.New(sys.heap)
        defer ar.Free()
        var placed := try List[Instance].WithCapacity(&ar, many_instances)
        for i in 0..many_instances {
            try placed.Push(Instance(
                transform: IdentityPlacement,
                index: Cast[u32](i),
                mask: 0xFF,
                bottom: &bottom,
            ))
        }

        // First abandoned >4 MiB BuildTopLevel allocates one 8 MiB staging buffer.
        {
            var enc := try dev.Encoder("dxrq_ab_warm")
            onerr enc.Abandon()
            try enc.BuildTopLevel(&top, placed.Items(), &scratch, 0)
            enc.Abandon()
        }
        shared_after_first := dev.Memory().shared.reserved

        // Also queue a Device.WriteBuffer to verify DiscardEncoderUploads preserves
        // pending pre-submit writes while still reclaiming encoder staging buffers.
        var du := NoBufferUsage
        du.storage = true
        du.copy_src = true
        du.copy_dst = true
        keep_buf := try dev.NewTypedBuffer[u32](4, du, "dxrq_ab_keep")
        defer keep_buf.Close(mut dev)
        keep_vals: [4]u32 = [11, 22, 33, 44]
        try dev.WriteTyped(&keep_buf, 0, &keep_vals)

        for _ in 0..6 {
            var enc := try dev.Encoder("dxrq_ab_loop")
            onerr enc.Abandon()
            try enc.BuildTopLevel(&top, placed.Items(), &scratch, 0)
            enc.Abandon()
        }
        // Staging buffer must be reused — shared reserved memory must not grow by 6 * 8 MiB!
        Assert(dev.Memory().shared.reserved <= shared_after_first + 4194304)

        var got_keep: [4]u32 = [0; 4]
        try dev.ReadTyped(sys.io, &keep_buf, 0, mut got_keep[..])
        Assert(got_keep[0] == 11 && got_keep[1] == 22 && got_keep[2] == 33 && got_keep[3] == 44)
    }
}
