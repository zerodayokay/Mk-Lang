// Why: synchronous texture readback needs a temporary D3D12 READBACK buffer,
// command-list recording on the system stack, fence wait, and row-pitch
// unpacking from D3D12's 256-byte row alignment back to tight rows.
//
// What: ReadTexRecordArgs, ReadTexRecordSys, ReadbackMapArgs, ReadbackMapSys,
// ReadbackUnmapSys, and Device.ReadTextureSync.
//
// How: creates a temporary READBACK buffer, records CopyTextureRegion with
// pre-submit flushes via SysRun, waits for completion (re-waiting uncanceled
// on cancellation so the buffer stays live), maps, copies tight rows into the
// caller's arena, and unmaps.

import c.windows
import c.dxgi
import c.d3d12
import std.raw

struct ReadTexRecordArgs {
    dev: *Device
    alloc: *d3d12.ID3D12CommandAllocator
    src_res: *d3d12.ID3D12Resource
    rb_res: *d3d12.ID3D12Resource
    dxgi_fmt: u32
    states: *u16
    mip: int
    layer: int
    x: int
    y: int
    width: int
    height: int
    layers: int
    bw: int
    bh: int
    total_mips: int
    total_layers: int
    is_3d: bool
    plane: int
    row_pitch: int
    slice_bytes: int
    serial: u64
    hr: windows.Hresult
    executed: bool
}

ReadTexRecordSys(arg: *u8) {
    if Target.os != Os.Windows {
        return
    }
    unsafe "arg points to live ReadTexRecordArgs" {
        p := raw.PtrCast[u8, ReadTexRecordArgs](arg)
        d := (*p).dev
        cmd := (*d).cmd_list
        hr := (*(*p).alloc).Reset()
        if hr < 0 {
            (*p).hr = hr
            return
        }
        hr2 := (*cmd).Reset((*p).alloc, raw.Null[d3d12.ID3D12PipelineState]())
        if hr2 < 0 {
            (*p).hr = hr2
            return
        }
        RecordPendingZerosAndUploads(d, cmd)
        bx := ((*p).width + (*p).bw - 1) / (*p).bw
        by := ((*p).height + (*p).bh - 1) / (*p).bh
        cw := bx * (*p).bw
        ch := by * (*p).bh
        for li in 0..(*p).layers {
            st_idx := if (*p).is_3d { 0 } else { li }
            before := MapResStateFor(raw.Read(raw.Offset((*p).states, st_idx)), true)
            sub := if (*p).is_3d {
                Cast[windows.Uint]((*p).mip)
            } else {
                Cast[windows.Uint]((*p).mip + ((*p).layer + li) * (*p).total_mips + (*p).plane * (*p).total_mips * (*p).total_layers)
            }
            EmitTransition(cmd, (*p).src_res, sub, before, d3d12.D3d12ResourceStateCopySource)
            var dst_loc := Zero[d3d12.D3d12TextureCopyLocation]()
            dst_loc.p_resource = (*p).rb_res
            dst_loc.type_ = d3d12.D3d12TextureCopyTypePlacedFootprint
            dst_loc.anon0.SetPlacedFootprint(d3d12.D3d12PlacedSubresourceFootprint(
                offset: Cast[u64](li * (*p).slice_bytes),
                footprint: d3d12.D3d12SubresourceFootprint(
                    format: Cast[dxgi.DxgiFormat]((*p).dxgi_fmt),
                    width: Cast[windows.Uint](cw),
                    height: Cast[windows.Uint](ch),
                    depth: 1,
                    row_pitch: Cast[windows.Uint]((*p).row_pitch),
                ),
            ))
            var src_loc := Zero[d3d12.D3d12TextureCopyLocation]()
            src_loc.p_resource = (*p).src_res
            src_loc.type_ = d3d12.D3d12TextureCopyTypeSubresourceIndex
            src_loc.anon0.SetSubresourceIndex(sub)
            src_z: windows.Uint = if (*p).is_3d { Cast[windows.Uint]((*p).layer + li) } else { 0 }
            var bx_src := d3d12.D3d12Box(
                left: Cast[windows.Uint]((*p).x),
                top: Cast[windows.Uint]((*p).y),
                front: src_z,
                right: Cast[windows.Uint]((*p).x + cw),
                bottom: Cast[windows.Uint]((*p).y + ch),
                back: src_z + 1,
            )
            (*cmd).CopyTextureRegion(raw.Of(&dst_loc), 0, 0, 0, raw.Of(&src_loc), raw.Of(&bx_src))
            EmitTransition(cmd, (*p).src_res, sub, d3d12.D3d12ResourceStateCopySource, before)
        }
        hr3 := (*cmd).Close()
        if hr3 < 0 {
            (*p).hr = hr3
            return
        }
        var lists: [1]*d3d12.ID3D12CommandList = [raw.PtrCast[
            d3d12.ID3D12GraphicsCommandList,
            d3d12.ID3D12CommandList,
        ](cmd)]
        (*(*d).queue).ExecuteCommandLists(1, raw.Of(&lists[0]))
        (*p).executed = true
        (*p).hr = (*(*d).queue).Signal((*d).fence, (*p).serial)
    }
}

struct ReadbackMapArgs {
    res: *d3d12.ID3D12Resource
    end_bytes: u64
    out_ptr: *u8
    hr: windows.Hresult
}

ReadbackMapSys(arg: *u8) {
    if Target.os != Os.Windows {
        return
    }
    unsafe "arg points to live ReadbackMapArgs" {
        p := raw.PtrCast[u8, ReadbackMapArgs](arg)
        var mp: *void = raw.Null[void]()
        rng := d3d12.D3d12Range(begin: 0, end: (*p).end_bytes)
        hr := (*(*p).res).Map(0, raw.Of(&rng), raw.OfMut(mut mp))
        (*p).hr = hr
        if hr >= 0 && !raw.IsNull(mp) {
            (*p).out_ptr = raw.PtrCast[void, u8](mp)
        }
    }
}

ReadbackUnmapSys(arg: *u8) {
    if Target.os != Os.Windows {
        return
    }
    unsafe "arg points to *ID3D12Resource" {
        pp := raw.PtrCast[u8, *d3d12.ID3D12Resource](arg)
        res := raw.Read(pp)
        if !raw.IsNull(res) {
            empty_r := Zero[d3d12.D3d12Range]()
            (*res).Unmap(0, raw.Of(&empty_r))
        }
    }
}

/// Copies a texture region into a temporary READBACK buffer, waits, and returns tight rows in a.
export Device.ReadTextureSync(
    mut self,
    a: &Arena,
    io: Io,
    src_nh: u64,
    mip: int,
    layer: int,
    x: int,
    y: int,
    width: int,
    height: int,
    aspect: u8,
    states: []u16,
    need_bytes: int,
    serial: u64,
): Error![]u8 from a {
    return try self.ReadTextureSlicesSync(
        a,
        io,
        src_nh,
        mip,
        layer,
        x,
        y,
        width,
        height,
        states.Len(),
        aspect,
        states,
        need_bytes,
        serial,
    )
}

/// Copies a texture region with an explicit layer/depth-slice count
/// (supporting 3D textures whose depth exceeds 256).
export Device.ReadTextureSlicesSync(
    mut self,
    a: &Arena,
    io: Io,
    src_nh: u64,
    mip: int,
    layer: int,
    x: int,
    y: int,
    width: int,
    height: int,
    layers: int,
    aspect: u8,
    states: []u16,
    need_bytes: int,
    serial: u64,
): Error![]u8 from a {
    if Target.os != Os.Windows {
        fail Unsupported
    }
    if self.lost {
        fail DxFail(kind: self.loss_reason, code: 0, call: CallMap, at: -1)
    }
    var src_res := raw.Null[d3d12.ID3D12Resource]()
    var dxgi_fmt: u32 = 0
    var bw := 1
    var bh := 1
    var bbytes := 4
    var total_mips := 1
    var total_layers := 1
    var tex_depth := 1
    unsafe "src_nh is a live DxTexture" {
        tp := raw.FromAddr[DxTexture](Trunc[uint](src_nh))
        src_res = (*tp).res
        dxgi_fmt = (*tp).dxgi_res
        bw = (*tp).block_w
        bh = (*tp).block_h
        bbytes = (*tp).block_bytes
        total_mips = (*tp).mips
        total_layers = (*tp).layers
        tex_depth = (*tp).depth
    }
    var copy_fmt := dxgi_fmt
    if aspect == 2 {
        bbytes = 1
        if dxgi_fmt == 44 || dxgi_fmt == 19 {
            copy_fmt = 62 // DXGI_FORMAT_R8_UINT
        }
    } else if aspect == 1 && dxgi_fmt == 19 {
        bbytes = 4
        copy_fmt = 41 // DXGI_FORMAT_R32_FLOAT
    }
    bx := (width + bw - 1) / bw
    by := (height + bh - 1) / bh
    row_bytes := bx * bbytes
    row_pitch := (row_bytes + D3d12RowPitchAlign - 1) & ~(D3d12RowPitchAlign - 1)
    placement_mask := int(D3d12PlacementAlign) - 1
    slice_bytes := (row_pitch * by + placement_mask) & ~placement_mask
    total_bytes := slice_bytes * layers

    desc := BufferResourceDesc(Cast[u64](total_bytes), d3d12.D3d12ResourceFlagNone)
    var rargs := CreateResArgs(
        dev: self.dev,
        heap_type: d3d12.D3d12HeapTypeReadback,
        desc,
        init_state: d3d12.D3d12ResourceStateCopyDest,
        is_readback: true,
        ..zero
    )
    SysRun(mut rargs, CreateResSys)
    if rargs.hr < 0 || raw.IsNull(rargs.out_res) {
        fail MapHrError(self, rargs.hr, CallCreateResource)
    }
    defer ReleaseResPtr(rargs.out_res, false)

    alloc_idx := try AcquireCmdAllocator(self)
    plane := if aspect == 2 { 1 } else { 0 }
    var rec_args := ReadTexRecordArgs(
        dev: raw.OfMut(self),
        alloc: self.cmd_allocs[alloc_idx].alloc,
        src_res,
        rb_res: rargs.out_res,
        dxgi_fmt: copy_fmt,
        states: raw.Data(states),
        mip,
        layer,
        x,
        y,
        width,
        height,
        layers,
        bw,
        bh,
        total_mips,
        total_layers,
        is_3d: tex_depth > 1,
        plane,
        row_pitch,
        slice_bytes,
        serial,
        ..zero
    )
    SysRun(mut rec_args, ReadTexRecordSys)
    if rec_args.executed {
        self.pending_zeros.Clear()
        self.pending_uploads.Clear()
    }
    self.RecordCommandSubmission(alloc_idx, serial, rec_args.executed, rec_args.hr >= 0)
    has_dbg_err := self.DrainInfoQueue()
    if rec_args.hr < 0 {
        e := MapHrError(self, rec_args.hr, CallExecuteCommandLists)
        if rec_args.executed && !self.lost {
            // The readback must stay live until the queued copy retires.
            var retry_serial := serial
            _ = self.WaitQueueIdle(io.NoCancel(), mut retry_serial) else {}
        }
        fail e
    }
    self.WaitSerial(io, serial) else e {
        match e {
            Canceled { _ = self.WaitSerial(io.NoCancel(), serial) else {} }
            _ {}
        }
        fail e
    }
    if has_dbg_err {
        fail DxFail(kind: ErrKind.DebugLayer, code: 0, call: CallExecuteCommandLists, at: -1)
    }

    var out := try a.Slice[u8](need_bytes)
    var map_args := ReadbackMapArgs(
        res: rargs.out_res,
        end_bytes: Cast[u64](total_bytes),
        ..zero
    )
    SysRun(mut map_args, ReadbackMapSys)
    if map_args.hr < 0 || raw.IsNull(map_args.out_ptr) {
        fail MapHrError(self, map_args.hr, CallMap)
    }
    src_u8 := map_args.out_ptr
    var dst_idx := 0
    for li in 0..layers {
        slice_base := li * slice_bytes
        for ry in 0..by {
            src_row_off := slice_base + ry * row_pitch
            unsafe "src_u8 + src_row_off has row_bytes and out has need_bytes" {
                raw.Copy(
                    raw.Offset(raw.DataMut(out), dst_idx),
                    raw.Offset(src_u8, src_row_off),
                    row_bytes,
                )
            }
            dst_idx += row_bytes
        }
    }
    var rb_res_unmap := rargs.out_res
    SysRun(mut rb_res_unmap, ReadbackUnmapSys)
    return out[..]
}
