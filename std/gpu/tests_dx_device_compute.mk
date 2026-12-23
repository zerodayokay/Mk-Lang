// Why: the portable std.gpu surface must drive D3D12 compute pipelines,
// buffer mapping/clearing, cancellation, and planted synchronization bug
// checks under Strict debug-layer validation.
//
// What: compute pipeline test, RunPlantedBugCheck, and sync/planted-bug tests
// for the portable D3D12 backend.
//
// How: reuses the D3D12 adapter and shader helpers in tests_dx_device.mk to
// run compute passes, readbacks, and planted fault verification.

test "dx portable compute: double, prefix_sum->post_invert UAV->SRV, ClearBuffer, MapWrite, deferred close" (sys: &System) {
    if r := DxTestSkipReason(sys.arena, sys.io) {
        _ = sys.Print("skip: {s}\n", (s: r)) else {}
        return
    }
    var dev := try OpenDxPortable(sys.heap, sys.io, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)

    dbl_cs := try LoadShaderPair(
        sys.arena,
        mut dev,
        DoubleCsSpirvZ,
        DoubleCsDxilZ,
        Stage.Compute,
        "CsMain",
        "dbl_cs",
    )
    defer dbl_cs.Close(mut dev)
    ps_cs := try LoadShaderPair(
        sys.arena,
        mut dev,
        PrefixSumCsSpirvZ,
        PrefixSumCsDxilZ,
        Stage.Compute,
        "CsMain",
        "ps_cs",
    )
    defer ps_cs.Close(mut dev)
    pi_cs := try LoadShaderPair(
        sys.arena,
        mut dev,
        PostInvertCsSpirvZ,
        PostInvertCsDxilZ,
        Stage.Compute,
        "CsMain",
        "pi_cs",
    )
    defer pi_cs.Close(mut dev)

    rw_bgl := try dev.NewBindGroupLayout(&[
        LayoutEntry(binding: 0, visibility: Visibility(vertex: false, fragment: false, compute: true), kind: BindingKind.Storage(read_only: false, min_size: 256, stride: 4)),
    ], "rw_bgl")
    defer rw_bgl.Close(mut dev)
    rw_bgls := [&rw_bgl]
    rw_pl := try dev.NewPipelineLayout(&rw_bgls, 0, "rw_pl")
    defer rw_pl.Close(mut dev)
    dbl_pipe := try dev.NewComputePipeline(sys.io, &rw_pl, &dbl_cs, "dbl_pipe")
    defer dbl_pipe.Close(mut dev)
    ps_pipe := try dev.NewComputePipeline(sys.io, &rw_pl, &ps_cs, "ps_pipe")
    defer ps_pipe.Close(mut dev)

    pi_bgl := try dev.NewBindGroupLayout(&[
        LayoutEntry(binding: 0, visibility: Visibility(vertex: false, fragment: false, compute: true), kind: BindingKind.Storage(read_only: true, min_size: 256, stride: 4)),
        LayoutEntry(binding: 1, visibility: Visibility(vertex: false, fragment: false, compute: true), kind: BindingKind.Storage(read_only: false, min_size: 256, stride: 4)),
    ], "pi_bgl")
    defer pi_bgl.Close(mut dev)
    pi_bgls := [&pi_bgl]
    pi_pl := try dev.NewPipelineLayout(&pi_bgls, 0, "pi_pl")
    defer pi_pl.Close(mut dev)
    pi_pipe := try dev.NewComputePipeline(sys.io, &pi_pl, &pi_cs, "pi_pipe")
    defer pi_pipe.Close(mut dev)

    var wu := NoBufferUsage
    wu.copy_src = true
    wu.map_write = true
    b_up := try dev.NewBuffer(256, wu, "b_up")
    defer b_up.Close(mut dev)
    {
        var mw := try dev.MapWrite(sys.io, &b_up, 0, 16)
        defer mw.Unmap()
        mw_b := mw.Bytes()
        WriteLeF32(mw_b, 0, 1.5)
        WriteLeF32(mw_b, 1, 2.5)
        WriteLeF32(mw_b, 2, 3.5)
        WriteLeF32(mw_b, 3, 4.5)
    }

    var su := NoBufferUsage
    su.storage = true
    su.copy_src = true
    su.copy_dst = true
    b_flt := try dev.NewBuffer(256, su, "b_flt")
    defer b_flt.Close(mut dev)
    b_a := try dev.NewBuffer(256, su, "b_a")
    defer b_a.Close(mut dev)
    b_b := try dev.NewBuffer(256, su, "b_b")
    defer b_b.Close(mut dev)

    var ru := NoBufferUsage
    ru.copy_dst = true
    ru.map_read = true
    b_rb := try dev.NewBuffer(256, ru, "b_rb")
    defer b_rb.Close(mut dev)

    var a_init := try sys.arena.Slice[u8](256)
    WriteLeU32(mut a_init[..], 0, 1)
    WriteLeU32(mut a_init[..], 1, 2)
    WriteLeU32(mut a_init[..], 2, 3)
    WriteLeU32(mut a_init[..], 3, 4)
    try dev.WriteBuffer(&b_a, 0, a_init[..])

    dbl_bg := try dev.NewBindGroup(
        &rw_bgl,
        &[BindEntry(binding: 0, bound: Bound.Buffer(b: &b_flt, offset: 0, size: 256))],
        "dbl_bg",
    )
    defer dbl_bg.Close(mut dev)
    ps_bg := try dev.NewBindGroup(
        &rw_bgl,
        &[BindEntry(binding: 0, bound: Bound.Buffer(b: &b_a, offset: 0, size: 256))],
        "ps_bg",
    )
    defer ps_bg.Close(mut dev)
    pi_bg := try dev.NewBindGroup(&pi_bgl, &[
        BindEntry(binding: 0, bound: Bound.Buffer(b: &b_a, offset: 0, size: 256)),
        BindEntry(binding: 1, bound: Bound.Buffer(b: &b_b, offset: 0, size: 256)),
    ], "pi_bg")
    defer pi_bg.Close(mut dev)

    var no_dyn: [0]u32 = []
    var enc := try dev.Encoder("comp_enc")
    onerr enc.Abandon()
    enc.CopyBuffer(&b_up, 0, &b_flt, 0, 256)
    var cp := enc.ComputePass("comp")
    cp.SetPipeline(&dbl_pipe)
    cp.SetBindGroup(0, &dbl_bg, &no_dyn)
    cp.Dispatch(1, 1, 1)
    // prefix_sum -> post_invert in same compute pass tests UAV->SRV transition.
    cp.SetPipeline(&ps_pipe)
    cp.SetBindGroup(0, &ps_bg, &no_dyn)
    cp.Dispatch(1, 1, 1)
    cp.SetPipeline(&pi_pipe)
    cp.SetBindGroup(0, &pi_bg, &no_dyn)
    cp.Dispatch(1, 1, 1)
    cp.End()
    enc.CopyBuffer(&b_flt, 0, &b_rb, 0, 16)
    enc.CopyBuffer(&b_b, 0, &b_rb, 16, 16)
    try enc.Submit()

    {
        mr := try dev.MapRead(sys.io, &b_rb, 0, 32)
        defer mr.Unmap()
        rb := mr.Bytes()
        Assert(ReadLeF32(
            rb,
            0,
        ) == 3.0 && ReadLeF32(rb, 1) == 5.0 && ReadLeF32(rb, 2) == 7.0 && ReadLeF32(rb, 3) == 9.0)
        Assert(ReadLeU32(rb, 4) == (1 ^ 0x00FFFFFF))
        Assert(ReadLeU32(rb, 5) == (3 ^ 0x00FFFFFF))
        Assert(ReadLeU32(rb, 6) == (6 ^ 0x00FFFFFF))
        Assert(ReadLeU32(rb, 7) == (10 ^ 0x00FFFFFF))
    }

    // ClearBuffer + deferred close immediately after Submit before WaitIdle.
    tmp_b := try dev.NewBuffer(256, su, "tmp_def")
    onerr tmp_b.Close(mut dev)
    var enc2 := try dev.Encoder("clr_enc")
    onerr enc2.Abandon()
    enc2.ClearBuffer(&b_b, 0, 256)
    enc2.ClearBuffer(&tmp_b, 0, 256)
    enc2.CopyBuffer(&b_b, 0, &b_rb, 0, 256)
    try enc2.Submit()
    tmp_b.Close(mut dev)
    try dev.WaitIdle(sys.io)

    mr2 := try dev.MapRead(sys.io, &b_rb, 0, 256)
    rb2 := mr2.Bytes()
    for i in 0..256 {
        Assert(rb2[i] == 0)
    }
    mr2.Unmap()
}

RunPlantedBugCheck(sys: &System, bug: PlantedBug): Error!(errs: int, warns: int, failed: bool) {
    var dev := try OpenDxPortable(sys.heap, sys.io, DebugMode.Strict)
    onerr dev.Abandon(sys.io)
    dev.SetPlantedBug(bug)

    var failed := false
    match bug {
        .SkipDecay {
            // Submit 1 uses b as CopySrc (read-only); Submit 2 clears b as CopyDst without decay reset.
            var su := NoBufferUsage
            su.copy_src = true
            su.copy_dst = true
            b := try dev.NewBuffer(256, su, "decay_b")
            defer b.Close(mut dev)
            b2 := try dev.NewBuffer(256, su, "decay_b2")
            defer b2.Close(mut dev)

            var enc2 := try dev.Encoder("e2")
            onerr enc2.Abandon()
            enc2.CopyBuffer(&b, 0, &b2, 0, 256)
            try enc2.Submit()
            try dev.WaitIdle(sys.io)

            var enc3 := try dev.Encoder("e3")
            onerr enc3.Abandon()
            enc3.ClearBuffer(&b, 0, 256)
            enc3.Submit() else {
                failed = true
                enc3.Abandon()
            }
            // SkipDecay emits a stale cross-list transition barrier from ResCopySrc -> ResCopyDst instead of promoting from COMMON.
            bars := &dev.state.Ref().dx_barriers
            if bars.Len() == 1 && bars.Items()[0].old_state == ResCopySrc && bars.Items()[0].new_state == ResCopyDst {
                failed = true
            }
            _ = dev.WaitIdle(sys.io) else { failed = true }
        }
        .SkipPassBarrier {
            var td := DefaultTextureDesc
            td.width = 4
            td.height = 4
            td.usage = TextureUsage(
                copy_src: true,
                copy_dst: false,
                sampled: false,
                render_target: true,
                storage: false,
                sealed: 0,
            )
            t := try dev.NewTexture(td)
            defer t.Close(mut dev)
            v := try dev.NewView(&t, DefaultViewDesc)
            defer v.Close(mut dev)
            var ru := NoBufferUsage
            ru.copy_dst = true
            rb := try dev.NewBuffer(256 * 4, ru, "pb_rb")
            defer rb.Close(mut dev)
            var enc := try dev.Encoder("pb_enc")
            onerr enc.Abandon()
            cols := [ColorAttachment(
                target: &v,
                resolve: none,
                load: Load.Clear(r: 0.2, g: 0.4, b: 0.6, a: 1.0),
                store: Store.Store,
            )]
            var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "pb"))
            rp.End()
            enc.CopyTextureToBuffer(
                TextureRegion(texture: &t, mip: 0, layer: 0, x: 0, y: 0, aspect: Aspect.All),
                &rb,
                DataLayout(offset: 0, bytes_per_row: 256, rows_per_layer: 4),
                Extent(width: 4, height: 4, layers: 1),
            )
            enc.Submit() else {
                failed = true
                enc.Abandon()
            }
            _ = dev.WaitIdle(sys.io) else { failed = true }
        }
        .SkipDirtyGroupOnLayout {
            // Pipe A and Pipe B have distinct PipelineLayouts ([bgl_u], 0). Switching A->B must re-emit
            // OpSetGroup for group 0; SkipDirtyGroupOnLayout skips marking DirtyGroup0, emitting only 1 OpSetGroup.
            q_vs := try LoadShaderPair(
                sys.arena,
                mut dev,
                QuadVsSpirvZ,
                QuadVsDxilZ,
                Stage.Vertex,
                "VsMain",
                "q_vs",
            )
            defer q_vs.Close(mut dev)
            q_ps := try LoadShaderPair(
                sys.arena,
                mut dev,
                QuadPsSpirvZ,
                QuadPsDxilZ,
                Stage.Fragment,
                "PsMain",
                "q_ps",
            )
            defer q_ps.Close(mut dev)
            bgl_u := try dev.NewBindGroupLayout(&[
                LayoutEntry(binding: 0, visibility: Visibility(vertex: false, fragment: true, compute: false), kind: BindingKind.Uniform(dynamic: false, min_size: 16)),
            ], "bgl_u")
            defer bgl_u.Close(mut dev)
            bgls := [&bgl_u]
            pl_a := try dev.NewPipelineLayout(&bgls, 0, "pl_a")
            defer pl_a.Close(mut dev)
            pl_b := try dev.NewPipelineLayout(&bgls, 0, "pl_b")
            defer pl_b.Close(mut dev)
            targets := [ColorOf(TextureFormat.Rgba8Unorm)]
            attrs := [VertexAttribute(location: 0, format: VertexFormat.Float32x2, offset: 0)]
            vls := [VertexLayout(stride: 8, step: StepMode.Vertex, attributes: &attrs)]
            var pd := DefaultRenderPipeline
            pd.vertex_layouts = &vls
            pd.targets = &targets
            pipe_a := try dev.NewRenderPipeline(sys.io, &pl_a, &q_vs, some(&q_ps), pd)
            defer pipe_a.Close(mut dev)
            pipe_b := try dev.NewRenderPipeline(sys.io, &pl_b, &q_vs, some(&q_ps), pd)
            defer pipe_b.Close(mut dev)

            var vu := NoBufferUsage
            vu.vertex = true
            vu.copy_dst = true
            vb := try dev.NewBuffer(12 * 4, vu, "vb")
            defer vb.Close(mut dev)
            var vbytes := try sys.arena.Slice[u8](12 * 4)
            q_xy: [12]f32 = [-1.0, -1.0, 1.0, -1.0, -1.0, 1.0, 1.0, -1.0, 1.0, 1.0, -1.0, 1.0]
            for i in 0..12 {
                WriteLeF32(mut vbytes[..], i, q_xy[i])
            }
            try dev.WriteBuffer(&vb, 0, vbytes[..])

            var uu := NoBufferUsage
            uu.uniform = true
            ub := try dev.NewBuffer(256, uu, "ub")
            defer ub.Close(mut dev)
            bg := try dev.NewBindGroup(
                &bgl_u,
                &[BindEntry(binding: 0, bound: Bound.Buffer(b: &ub, offset: 0, size: 16))],
                "bg",
            )
            defer bg.Close(mut dev)

            var td := DefaultTextureDesc
            td.width = 4
            td.height = 4
            td.usage = TextureUsage(
                copy_src: false,
                copy_dst: false,
                sampled: false,
                render_target: true,
                storage: false,
                sealed: 0,
            )
            rt := try dev.NewTexture(td)
            defer rt.Close(mut dev)
            rt_v := try dev.NewView(&rt, DefaultViewDesc)
            defer rt_v.Close(mut dev)

            var no_dyn: [0]u32 = []
            var enc := try dev.Encoder("dg_enc")
            onerr enc.Abandon()
            cols := [ColorAttachment(
                target: &rt_v,
                resolve: none,
                load: Load.Clear(r: 0.0, g: 0.0, b: 0.0, a: 1.0),
                store: Store.Store,
            )]
            var rp := enc.RenderPass(&PassDesc(colors: &cols, depth: none, label: "dg"))
            rp.SetPipeline(&pipe_a)
            rp.SetBindGroup(0, &bg, &no_dyn)
            rp.SetVertexBuffer(0, &vb, 0)
            rp.Draw(6, 1, 0, 0)
            rp.SetPipeline(&pipe_b)
            rp.Draw(6, 1, 0, 0)
            rp.End()
            enc.Submit() else {
                failed = true
                enc.Abandon()
            }
            // Draw 1: BarrierRef(2)+Begin(2)+Pipe(2)+Group(2)+VB(3)+VP(4)+Scissor(3)+Blend(3)+Stencil(2)+Draw(3)=26.
            // Draw 2: Pipe(2)+Draw(3)=5 without re-emitting SetGroup(2) -> total 32 words (+End 1 = 33).
            chks := dev.state.Ref().dx_chunks.Items()
            if chks.Len() == 1 && chks[0].len < 34 {
                failed = true
            }
            _ = dev.WaitIdle(sys.io) else { failed = true }
        }
        .SkipComputeUavBarrier {
            dbl_cs := try LoadShaderPair(
                sys.arena,
                mut dev,
                DoubleCsSpirvZ,
                DoubleCsDxilZ,
                Stage.Compute,
                "CsMain",
                "dbl_cs",
            )
            defer dbl_cs.Close(mut dev)
            rw_bgl := try dev.NewBindGroupLayout(&[
                LayoutEntry(binding: 0, visibility: Visibility(vertex: false, fragment: false, compute: true), kind: BindingKind.Storage(read_only: false, min_size: 256, stride: 4)),
            ], "rw_bgl")
            defer rw_bgl.Close(mut dev)
            rw_bgls := [&rw_bgl]
            rw_pl := try dev.NewPipelineLayout(&rw_bgls, 0, "rw_pl")
            defer rw_pl.Close(mut dev)
            dbl_pipe := try dev.NewComputePipeline(sys.io, &rw_pl, &dbl_cs, "dbl_pipe")
            defer dbl_pipe.Close(mut dev)

            var su := NoBufferUsage
            su.storage = true
            b := try dev.NewBuffer(256, su, "uav_b")
            defer b.Close(mut dev)
            bg := try dev.NewBindGroup(
                &rw_bgl,
                &[BindEntry(binding: 0, bound: Bound.Buffer(b: &b, offset: 0, size: 256))],
                "bg",
            )
            defer bg.Close(mut dev)
            var no_dyn: [0]u32 = []

            var enc := try dev.Encoder("uav_enc")
            onerr enc.Abandon()
            var cp := enc.ComputePass("cp")
            cp.SetPipeline(&dbl_pipe)
            cp.SetBindGroup(0, &bg, &no_dyn)
            cp.Dispatch(1, 1, 1)
            cp.Dispatch(1, 1, 1)
            cp.End()
            enc.Submit() else {
                failed = true
                enc.Abandon()
            }
            // SkipComputeUavBarrier omits the intra-pass UAV barrier between consecutive writable dispatches.
            if dev.state.Ref().dx_barriers.Len() == 0 {
                failed = true
            }
            _ = dev.WaitIdle(sys.io) else { failed = true }
        }
        _ {}
    }

    leaks := dev.Close(sys.io)
    Assert(leaks.native == 0)
    return (errs: leaks.errors, warns: leaks.warnings, failed)
}

test "dx portable sync & planted bugs: WaitIdle cancel, SkipDecay, SkipPassBarrier" (sys: &System) {
    if r := DxTestSkipReason(sys.arena, sys.io) {
        _ = sys.Print("skip: {s}\n", (s: r)) else {}
        return
    }
    var dev := try OpenDxPortable(sys.heap, sys.io, DebugMode.Strict)
    defer AssertCleanLeaks(sys, dev)

    var su := NoBufferUsage
    su.copy_dst = true
    b := try dev.NewBuffer(256, su, "wi_b")
    defer b.Close(mut dev)
    var enc := try dev.Encoder("wi_enc")
    onerr enc.Abandon()
    enc.ClearBuffer(&b, 0, 256)
    try enc.Submit()

    scope cscope := sys.io.Scope() {
        cscope.Cancel()
        _ = dev.WaitIdle(sys.io) else e {
            match e {
                Canceled {}
                _ { Assert(false) }
            }
        }
    }
    try dev.WaitIdle(sys.io)

    r_pb := try RunPlantedBugCheck(sys, PlantedBug.SkipPassBarrier)
    Assert(r_pb.failed || r_pb.errs > 0 || r_pb.warns > 0)

    r_dg := try RunPlantedBugCheck(sys, PlantedBug.SkipDirtyGroupOnLayout)
    Assert(r_dg.failed || r_dg.errs > 0 || r_dg.warns > 0)

    r_decay := try RunPlantedBugCheck(sys, PlantedBug.SkipDecay)
    Assert(r_decay.failed || r_decay.errs > 0 || r_decay.warns > 0)

    r_uav := try RunPlantedBugCheck(sys, PlantedBug.SkipComputeUavBarrier)
    Assert(r_uav.failed || r_uav.errs > 0 || r_uav.warns > 0)
}
