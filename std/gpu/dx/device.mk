// Why: DXGI adapter enumeration, D3D12 device opening, feature/format
// capability queries, and full resource teardown must run off task stacks,
// honour Target.os guards, and leave zero native leaks at Close.
//
// What: Adapters, Open and Device.Close.
//
// How: uses dl.Present for dxgi.dll and d3d12.dll, runs adapter probing,
// CheckFeatureSupport (FL 11.0, SM 6.0, binding tier 2, 44 formats), and
// device/zero-buffer creation on runtime.Blocking, and releases all COM
// interfaces and descriptor/buffer heaps on Close.

import c.windows
import c.dxgi
import c.d3d12
import std.raw
import std.dl
import std.rt
import std.runtime

const MaxTexDim: int = 16384
const MaxTexDim3D: int = 2048

MaxBufferSizeFromDesc(desc: &dxgi.DxgiAdapterDesc1): int {
    ded := Cast[u64](desc.dedicated_video_memory)
    shr := Cast[u64](desc.shared_system_memory)
    base := if ded > shr { ded } else { shr }
    var q := base / 4
    if q < 268435456 {
        q = 268435456
    }
    if q > 2147483648 {
        q = 2147483648
    }
    return Cast[int](q)
}

QueryD3d12ExtendedCaps(
    dev: *d3d12.ID3D12Device,
): (wave_ops: bool, wave_min: int, wave_max: int, shader_f16: bool, ray_query: bool) {
    if Target.os != Os.Windows || raw.IsNull(dev) {
        return (wave_ops: false, wave_min: 0, wave_max: 0, shader_f16: false, ray_query: false)
    }
    var wave_ops := false
    var wave_min := 0
    var wave_max := 0
    var shader_f16 := false
    unsafe "dev is a live ID3D12Device" {
        var o1 := Zero[d3d12.D3d12FeatureDataD3d12Options1]()
        if (*dev).CheckFeatureSupport(
            d3d12.D3d12FeatureD3d12Options1,
            raw.PtrCast[d3d12.D3d12FeatureDataD3d12Options1, void](raw.OfMut(mut o1)),
            Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataD3d12Options1]()),
        ) >= 0 && o1.wave_ops != 0 {
            wave_ops = true
            wave_min = int(o1.wave_lane_count_min)
            wave_max = int(o1.wave_lane_count_max)
        }
        var sm := Zero[d3d12.D3d12FeatureDataShaderModel]()
        sm.highest_shader_model = d3d12.D3dShaderModel62
        sm_ok := (*dev).CheckFeatureSupport(
            d3d12.D3d12FeatureShaderModel,
            raw.PtrCast[d3d12.D3d12FeatureDataShaderModel, void](raw.OfMut(mut sm)),
            Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataShaderModel]()),
        ) >= 0 && sm.highest_shader_model >= d3d12.D3dShaderModel62
        var o4 := Zero[d3d12.D3d12FeatureDataD3d12Options4]()
        o4_ok := (*dev).CheckFeatureSupport(
            d3d12.D3d12FeatureD3d12Options4,
            raw.PtrCast[d3d12.D3d12FeatureDataD3d12Options4, void](raw.OfMut(mut o4)),
            Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataD3d12Options4]()),
        ) >= 0 && o4.native16bit_shader_ops_supported != 0
        shader_f16 = sm_ok && o4_ok
    }
    ray_query := QueryRayQuerySupport(dev)
    return (wave_ops, wave_min, wave_max, shader_f16, ray_query)
}

CheckDxRequestedExtFeatures(
    opts: &OpenOptions,
    wave_ops: bool,
    shader_f16: bool,
    ray_query: bool,
): ?ErrKind {
    if opts.req_ray_query && !ray_query { return some(ErrKind.MissingRayQuery) }
    if opts.req_shader_f16 && !shader_f16 { return some(ErrKind.MissingShaderF16) }
    if opts.req_storage_16bit && !shader_f16 { return some(ErrKind.MissingStorage16Bit) }
    if opts.req_subgroup_basic && !wave_ops { return some(ErrKind.MissingSubgroupBasic) }
    if opts.req_subgroup_vote && !wave_ops { return some(ErrKind.MissingSubgroupVote) }
    if opts.req_subgroup_arithmetic && !wave_ops { return some(ErrKind.MissingSubgroupArithmetic) }
    if opts.req_subgroup_ballot && !wave_ops { return some(ErrKind.MissingSubgroupBallot) }
    if opts.req_subgroup_shuffle && !wave_ops { return some(ErrKind.MissingSubgroupShuffle) }
    if opts.req_subgroup_shuffle_relative && !wave_ops { return some(ErrKind.MissingSubgroupShuffleRelative) }
    if opts.req_subgroup_clustered && !wave_ops { return some(ErrKind.MissingSubgroupClustered) }
    if opts.req_subgroup_quad && !wave_ops { return some(ErrKind.MissingSubgroupQuad) }
    return none
}

MakeCmdSig(
    dev: *d3d12.ID3D12Device,
    arg_type: d3d12.D3d12IndirectArgumentType,
    stride: windows.Uint,
): *d3d12.ID3D12CommandSignature {
    if Target.os != Os.Windows || raw.IsNull(dev) {
        return raw.Null[d3d12.ID3D12CommandSignature]()
    }
    unsafe "dev is a live ID3D12Device" {
        var ad := Zero[d3d12.D3d12IndirectArgumentDesc]()
        ad.type_ = arg_type
        var desc := Zero[d3d12.D3d12CommandSignatureDesc]()
        desc.byte_stride = stride
        desc.num_argument_descs = 1
        desc.p_argument_descs = raw.Of(&ad)
        var ptr: *void = raw.Null[void]()
        hr := (*dev).CreateCommandSignature(
            raw.Of(&desc),
            raw.Null[d3d12.ID3D12RootSignature](),
            raw.Of(&d3d12.IidID3D12CommandSignature),
            raw.OfMut(mut ptr),
        )
        if hr < 0 || raw.IsNull(ptr) {
            return raw.Null[d3d12.ID3D12CommandSignature]()
        }
        return raw.PtrCast[void, d3d12.ID3D12CommandSignature](ptr)
    }
}

Utf16ZLen(units: []windows.Wchar): int {
    var total := 0
    var i := 0
    for i < units.Len() {
        u := u32(units[i])
        if u == 0 {
            break
        }
        var cp: u32 = u
        if u >= 0xD800 && u <= 0xDBFF && i + 1 < units.Len() {
            lo := u32(units[i + 1])
            if lo >= 0xDC00 && lo <= 0xDFFF {
                cp = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00)
                i += 1
            } else {
                cp = 0xFFFD
            }
        } else if u >= 0xDC00 && u <= 0xDFFF {
            cp = 0xFFFD
        }
        if cp < 0x80 {
            total += 1
        } else if cp < 0x800 {
            total += 2
        } else if cp < 0x10000 {
            total += 3
        } else {
            total += 4
        }
        i += 1
    }
    return total
}

Utf16ZEncode(dst: mut []u8, units: []windows.Wchar) {
    var out := 0
    var i := 0
    for i < units.Len() {
        u := u32(units[i])
        if u == 0 {
            break
        }
        var cp: u32 = u
        if u >= 0xD800 && u <= 0xDBFF && i + 1 < units.Len() {
            lo := u32(units[i + 1])
            if lo >= 0xDC00 && lo <= 0xDFFF {
                cp = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00)
                i += 1
            } else {
                cp = 0xFFFD
            }
        } else if u >= 0xDC00 && u <= 0xDFFF {
            cp = 0xFFFD
        }
        if cp < 0x80 {
            dst[out] = Trunc[u8](cp)
            out += 1
        } else if cp < 0x800 {
            dst[out] = Trunc[u8](0xC0 | (cp >> 6))
            dst[out + 1] = Trunc[u8](0x80 | (cp & 0x3F))
            out += 2
        } else if cp < 0x10000 {
            dst[out] = Trunc[u8](0xE0 | (cp >> 12))
            dst[out + 1] = Trunc[u8](0x80 | ((cp >> 6) & 0x3F))
            dst[out + 2] = Trunc[u8](0x80 | (cp & 0x3F))
            out += 3
        } else {
            dst[out] = Trunc[u8](0xF0 | (cp >> 18))
            dst[out + 1] = Trunc[u8](0x80 | ((cp >> 12) & 0x3F))
            dst[out + 2] = Trunc[u8](0x80 | ((cp >> 6) & 0x3F))
            dst[out + 3] = Trunc[u8](0x80 | (cp & 0x3F))
            out += 4
        }
        i += 1
    }
}

Utf16ZToStr(a: &Arena, units: []windows.Wchar): OutOfMemory!str from a {
    n := Utf16ZLen(units)
    if n == 0 {
        return ""
    }
    var out := try a.Slice[u8](n)
    Utf16ZEncode(mut out[..], units)
    return rt.StrFrom(out[..]) else { "" }
}

Utf16ZToHeapStr(
    a: &Alloc,
    units: []windows.Wchar,
): OutOfMemory!(ptr: *u8, len: int, text: str) from a {
    n := Utf16ZLen(units)
    if n == 0 {
        unsafe "non-null dangling address used only for zero-length views" {
            return (ptr: raw.FromAddr[u8](1), len: 0, text: "")
        }
    }
    unsafe "allocates n bytes on a and encodes valid UTF-8 into them" {
        p := a.Bytes(n, 1)
        if raw.IsNull(p) {
            fail OutOfMemory
        }
        s := raw.SliceMut(p, n)
        Utf16ZEncode(s, units)
        txt := rt.StrFrom(raw.Slice(p, n)) else { "" }
        return (ptr: p, len: n, text: txt)
    }
}

PackLuid(l: windows.Luid): u64 {
    return u64(l.low_part) | (u64(Cast[u32](l.high_part)) << 32)
}

UnpackLuid(v: u64): windows.Luid {
    return windows.Luid(
        low_part: Cast[windows.Dword](v & 0xFFFFFFFF),
        high_part: Cast[windows.Long](Cast[u32](v >> 32)),
    )
}

CheckD3d12BaseCaps(dev: *d3d12.ID3D12Device): bool {
    if Target.os != Os.Windows || raw.IsNull(dev) {
        return false
    }
    unsafe "dev is a live ID3D12Device" {
        var sm := Zero[d3d12.D3d12FeatureDataShaderModel]()
        sm.highest_shader_model = d3d12.D3dShaderModel60
        hr_sm := (*dev).CheckFeatureSupport(
            d3d12.D3d12FeatureShaderModel,
            raw.PtrCast[d3d12.D3d12FeatureDataShaderModel, void](raw.OfMut(mut sm)),
            Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataShaderModel]()),
        )
        if hr_sm < 0 || sm.highest_shader_model < d3d12.D3dShaderModel60 {
            return false
        }
        var opts := Zero[d3d12.D3d12FeatureDataD3d12Options]()
        hr_op := (*dev).CheckFeatureSupport(
            d3d12.D3d12FeatureD3d12Options,
            raw.PtrCast[d3d12.D3d12FeatureDataD3d12Options, void](raw.OfMut(mut opts)),
            Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataD3d12Options]()),
        )
        if hr_op < 0 || opts.resource_binding_tier < d3d12.D3d12ResourceBindingTier2 {
            return false
        }
    }
    return true
}

QueryFormatCapsRow(
    dev: *d3d12.ID3D12Device,
    dxgi_res: u32,
    dxgi_rtv_dsv: u32,
    dxgi_srv: u32,
    f32_filter: bool,
): FormatRowCaps {
    var out := Zero[FormatRowCaps]()
    if Target.os != Os.Windows || raw.IsNull(dev) {
        return out
    }
    unsafe "dev is a live ID3D12Device" {
        if dxgi_srv != 0 {
            var fs := Zero[d3d12.D3d12FeatureDataFormatSupport]()
            fs.format = Cast[dxgi.DxgiFormat](dxgi_srv)
            if (*dev).CheckFeatureSupport(
                d3d12.D3d12FeatureFormatSupport,
                raw.PtrCast[d3d12.D3d12FeatureDataFormatSupport, void](raw.OfMut(mut fs)),
                Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataFormatSupport]()),
            ) >= 0 {
                s1 := fs.support1
                s2 := fs.support2
                has_sample := (s1 & d3d12.D3d12FormatSupport1ShaderSample) != 0
                has_load := (s1 & d3d12.D3d12FormatSupport1ShaderLoad) != 0
                out.sampled = has_sample || has_load
                is_f32 := dxgi_srv == 41 || dxgi_srv == 16 || dxgi_srv == 2
                out.filterable = if is_f32 { f32_filter && has_sample } else { has_sample }
                has_uav := (s1 & d3d12.D3d12FormatSupport1TypedUnorderedAccessView) != 0
                has_uav_rw := (s2 & d3d12.D3d12FormatSupport2UavTypedLoad) != 0 && (s2 & d3d12.D3d12FormatSupport2UavTypedStore) != 0
                out.storage = has_uav && has_uav_rw
            }
        }
        q_rt := if dxgi_rtv_dsv != 0 { dxgi_rtv_dsv } else { dxgi_res }
        if q_rt != 0 {
            var fs := Zero[d3d12.D3d12FeatureDataFormatSupport]()
            fs.format = Cast[dxgi.DxgiFormat](q_rt)
            if (*dev).CheckFeatureSupport(
                d3d12.D3d12FeatureFormatSupport,
                raw.PtrCast[d3d12.D3d12FeatureDataFormatSupport, void](raw.OfMut(mut fs)),
                Cast[windows.Uint](SizeOf[d3d12.D3d12FeatureDataFormatSupport]()),
            ) >= 0 {
                s1 := fs.support1
                out.render_target = (s1 & d3d12.D3d12FormatSupport1RenderTarget) != 0
                out.blendable = (s1 & d3d12.D3d12FormatSupport1Blendable) != 0
                out.multisample = (s1 & d3d12.D3d12FormatSupport1MultisampleRendertarget) != 0
                out.resolve = (s1 & d3d12.D3d12FormatSupport1MultisampleResolve) != 0
                out.depth_stencil = (s1 & d3d12.D3d12FormatSupport1DepthStencil) != 0
            }
        }
    }
    return out
}

CapsSatisfy(got: FormatRowCaps, req: FormatRowCaps): bool {
    if req.sampled && !got.sampled { return false }
    if req.filterable && !got.filterable { return false }
    if req.render_target && !got.render_target { return false }
    if req.blendable && !got.blendable { return false }
    if req.multisample && !got.multisample { return false }
    if req.resolve && !got.resolve { return false }
    if req.depth_stencil && !got.depth_stencil { return false }
    return true
}

struct RawAdapterRec {
    luid: u64
    vendor: u32
    device: u32
    is_software: bool
    max_buffer_size: int
    wave_ops: bool
    wave_min: int
    wave_max: int
    shader_f16: bool
    ray_query: bool
    versions: AdapterVersions
    desc_utf16: [128]windows.Wchar
}

struct EnumAdaptersArgs {
    a: *Arena
    out: *List[AdapterInfo]
    hr: windows.Hresult
    oom: bool
}

ProbeAdapterCandidate(
    ad: *dxgi.IdxgiAdapter1,
    format_dxgi: []u32,
    format_guar: []FormatRowCaps,
): ?RawAdapterRec {
    if Target.os != Os.Windows || raw.IsNull(ad) {
        return none
    }
    var desc := Zero[dxgi.DxgiAdapterDesc1]()
    var versions := Zero[AdapterVersions]()
    var ext_wave := false
    var ext_wmin := 0
    var ext_wmax := 0
    var ext_f16 := false
    var ext_rq := false
    var dev_ptr: *void = raw.Null[void]()
    unsafe "ad is a live IDXGIAdapter1" {
        if (*ad).GetDesc1(raw.OfMut(mut desc)) < 0 {
            return none
        }
        dhr := d3d12.D3D12CreateDevice(
            raw.PtrCast[dxgi.IdxgiAdapter1, windows.IUnknown](ad),
            d3d12.D3dFeatureLevel110,
            raw.Of(&d3d12.IidID3D12Device),
            raw.OfMut(mut dev_ptr),
        )
        if dhr < 0 || raw.IsNull(dev_ptr) {
            return none
        }
        dev := raw.PtrCast[void, d3d12.ID3D12Device](dev_ptr)
        var caps_ok := CheckD3d12BaseCaps(dev)
        if caps_ok && format_dxgi.Len() >= 132 && format_guar.Len() >= 44 {
            for fi in 0..44 {
                dx_res := format_dxgi[fi * 3]
                dx_rt := format_dxgi[fi * 3 + 1]
                dx_srv := format_dxgi[fi * 3 + 2]
                row := QueryFormatCapsRow(dev, dx_res, dx_rt, dx_srv, false)
                if !CapsSatisfy(row, format_guar[fi]) {
                    caps_ok = false
                    break
                }
            }
        }
        if caps_ok {
            ec := QueryD3d12ExtendedCaps(dev)
            ext_wave = ec.wave_ops
            ext_wmin = ec.wave_min
            ext_wmax = ec.wave_max
            ext_f16 = ec.shader_f16
            // Keep WARP software adapters reporting ray_query = false even on
            // Windows builds where WARP exposes software DXR emulation.
            ext_rq = (desc.flags & dxgi.DxgiAdapterFlagSoftware) == 0 && ec.ray_query
        }
        versions = ReadVersions(ad, dev)
        _ = (*dev).Release()
        if !caps_ok {
            return none
        }
    }
    is_sw := (desc.flags & dxgi.DxgiAdapterFlagSoftware) != 0
    return some(RawAdapterRec(
        luid: PackLuid(desc.adapter_luid),
        vendor: desc.vendor_id,
        device: desc.device_id,
        is_software: is_sw,
        max_buffer_size: MaxBufferSizeFromDesc(&desc),
        wave_ops: ext_wave,
        wave_min: ext_wmin,
        wave_max: ext_wmax,
        shader_f16: ext_f16,
        ray_query: ext_rq,
        versions,
        desc_utf16: desc.description,
    ))
}

struct ListJobState {
    dxgi_ptr: *u32
    dxgi_len: int
    guar_ptr: *FormatRowCaps
    guar_len: int
    recs: [16]RawAdapterRec
    rec_count: int
    hr: windows.Hresult
}

ListAdaptersJob(addr: uint): uint {
    if Target.os != Os.Windows {
        return addr
    }
    unsafe "addr points to live ListJobState on caller frame" {
        p := raw.FromAddr[ListJobState](addr)
        var fac_ptr: *void = raw.Null[void]()
        fhr := dxgi.CreateDXGIFactory2(0, raw.Of(&dxgi.IidIdxgiFactory6), raw.OfMut(mut fac_ptr))
        (*p).hr = fhr
        if fhr < 0 || raw.IsNull(fac_ptr) {
            return addr
        }
        fac := raw.PtrCast[void, dxgi.IdxgiFactory6](fac_ptr)
        dxgi_sl := raw.Slice((*p).dxgi_ptr, (*p).dxgi_len)
        guar_sl := raw.Slice((*p).guar_ptr, (*p).guar_len)

        var idx: windows.Uint = 0
        for (*p).rec_count < 16 {
            var ad_ptr: *void = raw.Null[void]()
            ehr := (*fac).EnumAdapterByGpuPreference(
                idx,
                dxgi.DxgiGpuPreferenceHighPerformance,
                raw.Of(&dxgi.IidIdxgiAdapter1),
                raw.OfMut(mut ad_ptr),
            )
            if ehr < 0 || raw.IsNull(ad_ptr) {
                break
            }
            ad := raw.PtrCast[void, dxgi.IdxgiAdapter1](ad_ptr)
            if rec_opt := ProbeAdapterCandidate(ad, dxgi_sl, guar_sl) {
                if !rec_opt.is_software {
                    var seen := false
                    for k in 0..(*p).rec_count {
                        if (*p).recs[k].luid == rec_opt.luid {
                            seen = true
                            break
                        }
                    }
                    if !seen {
                        (*p).recs[(*p).rec_count] = rec_opt
                        (*p).rec_count += 1
                    }
                }
            }
            _ = (*ad).Release()
            idx += 1
        }

        // Append WARP software adapter if present.
        var warp_ptr: *void = raw.Null[void]()
        if (*fac).EnumWarpAdapter(
            raw.Of(&dxgi.IidIdxgiAdapter1),
            raw.OfMut(mut warp_ptr),
        ) >= 0 && !raw.IsNull(warp_ptr) {
            wad := raw.PtrCast[void, dxgi.IdxgiAdapter1](warp_ptr)
            if rec_opt := ProbeAdapterCandidate(wad, dxgi_sl, guar_sl) {
                if (*p).rec_count < 16 {
                    (*p).recs[(*p).rec_count] = rec_opt
                    (*p).rec_count += 1
                }
            }
            _ = (*wad).Release()
        }
        _ = (*fac).Release()
    }
    return addr
}

/// Lists qualifying D3D12 adapters (hardware first, then WARP) via DXGI on runtime.Blocking.
export Adapters(
    a: &Arena,
    io: Io,
    format_dxgi_triples: []u32,
    format_guaranteed: []FormatRowCaps,
): Error!List[AdapterInfo] from a {
    if Target.os != Os.Windows {
        fail Unsupported
    }
    if !dl.Present(io, dxgi.CreateDXGIFactory2) || !dl.Present(io, d3d12.D3D12CreateDevice) {
        fail Unsupported
    }
    var st := ListJobState(
        dxgi_ptr: raw.Data(format_dxgi_triples),
        dxgi_len: format_dxgi_triples.Len(),
        guar_ptr: raw.Data(format_guaranteed),
        guar_len: format_guaranteed.Len(),
        recs: [Zero[RawAdapterRec](); 16],
        rec_count: 0,
        hr: 0,
    )
    _ = try runtime.Blocking(io, raw.Addr(raw.OfMut(mut st)), ListAdaptersJob)
    if st.hr < 0 {
        fail DxFail(kind: ErrKind.Driver, code: i64(st.hr), call: CallCreateFactory, at: -1)
    }
    var out := List[AdapterInfo].New(a)
    for i in 0..st.rec_count {
        r := &st.recs[i]
        name := try Utf16ZToStr(a, &r.desc_utf16)
        try out.Push(AdapterInfo(
            luid: r.luid,
            name,
            vendor: r.vendor,
            device: r.device,
            is_software: r.is_software,
            max_texture_size: MaxTexDim,
            max_texture_size_3d: MaxTexDim3D,
            max_buffer_size: r.max_buffer_size,
            wave_ops: r.wave_ops,
            wave_min: r.wave_min,
            wave_max: r.wave_max,
            shader_f16: r.shader_f16,
            ray_query: r.ray_query,
            versions: r.versions,
        ))
    }
    return out
}

struct OpenJobState {
    opts: OpenOptions
    dxgi_ptr: *u32
    dxgi_len: int
    guar_ptr: *FormatRowCaps
    guar_len: int
    factory: *dxgi.IdxgiFactory6
    dev: *d3d12.ID3D12Device
    dev5: *d3d12.ID3D12Device5
    queue: *d3d12.ID3D12CommandQueue
    info_queue: *d3d12.ID3D12InfoQueue
    cmd_alloc: *d3d12.ID3D12CommandAllocator
    cmd_list: *d3d12.ID3D12GraphicsCommandList
    cmd_list4: *d3d12.ID3D12GraphicsCommandList4
    fence: *d3d12.ID3D12Fence
    fence_event: uint
    zero_buf: *d3d12.ID3D12Resource
    nw_indirect_buf: *d3d12.ID3D12Resource
    cmd_sig_draw: *d3d12.ID3D12CommandSignature
    cmd_sig_draw_indexed: *d3d12.ID3D12CommandSignature
    cmd_sig_dispatch: *d3d12.ID3D12CommandSignature
    tearing_ok: bool
    ad_rec: RawAdapterRec
    caps: [44]FormatRowCaps
    err_kind: ErrKind
    has_err: bool
    hr: windows.Hresult
    call: u8
}

TryCreateDeviceOnAdapter(
    ad: *dxgi.IdxgiAdapter1,
    opts: &OpenOptions,
    dxgi_sl: []u32,
    guar_sl: []FormatRowCaps,
    out_dev: mut *d3d12.ID3D12Device,
    out_caps: mut [44]FormatRowCaps,
    out_rec: mut RawAdapterRec,
    out_missing: mut ?ErrKind,
): bool {
    if Target.os != Os.Windows || raw.IsNull(ad) {
        return false
    }
    var desc := Zero[dxgi.DxgiAdapterDesc1]()
    unsafe "ad is a live IDXGIAdapter1" {
        if (*ad).GetDesc1(raw.OfMut(mut desc)) < 0 {
            return false
        }
    }
    is_sw := (desc.flags & dxgi.DxgiAdapterFlagSoftware) != 0
    if opts.software && !is_sw {
        return false
    }
    var dev_ptr: *void = raw.Null[void]()
    unsafe "ad is live" {
        dhr := d3d12.D3D12CreateDevice(
            raw.PtrCast[dxgi.IdxgiAdapter1, windows.IUnknown](ad),
            d3d12.D3dFeatureLevel110,
            raw.Of(&d3d12.IidID3D12Device),
            raw.OfMut(mut dev_ptr),
        )
        if dhr < 0 || raw.IsNull(dev_ptr) {
            return false
        }
        dev := raw.PtrCast[void, d3d12.ID3D12Device](dev_ptr)
        if !CheckD3d12BaseCaps(dev) {
            _ = (*dev).Release()
            return false
        }
        var ok := true
        for fi in 0..44 {
            dx_res := dxgi_sl[fi * 3]
            dx_rt := dxgi_sl[fi * 3 + 1]
            dx_srv := dxgi_sl[fi * 3 + 2]
            row := QueryFormatCapsRow(dev, dx_res, dx_rt, dx_srv, opts.req_f32_filter)
            if !CapsSatisfy(row, guar_sl[fi]) {
                ok = false
                break
            }
            if opts.req_f32_filter && (dx_srv == 41 || dx_srv == 16 || dx_srv == 2) && !row.filterable {
                ok = false
                break
            }
            out_caps[fi] = row
        }
        if !ok {
            _ = (*dev).Release()
            return false
        }
        ec := QueryD3d12ExtendedCaps(dev)
        rq_ok := !is_sw && ec.ray_query
        if miss := CheckDxRequestedExtFeatures(opts, ec.wave_ops, ec.shader_f16, rq_ok) {
            *out_missing = some(miss)
            _ = (*dev).Release()
            return false
        }
        *out_dev = dev
        *out_rec = RawAdapterRec(
            luid: PackLuid(desc.adapter_luid),
            vendor: desc.vendor_id,
            device: desc.device_id,
            is_software: is_sw,
            max_buffer_size: MaxBufferSizeFromDesc(&desc),
            wave_ops: ec.wave_ops,
            wave_min: ec.wave_min,
            wave_max: ec.wave_max,
            shader_f16: ec.shader_f16,
            ray_query: rq_ok,
            versions: ReadVersions(ad, dev),
            desc_utf16: desc.description,
        )
    }
    return true
}

CleanupOpenPartial(p: *OpenJobState) {
    if Target.os != Os.Windows {
        return
    }
    unsafe "cleanup partially created COM objects in OpenJobState" {
        if !raw.IsNull((*p).cmd_sig_dispatch) { _ = (*(*p).cmd_sig_dispatch).Release() }
        if !raw.IsNull((*p).cmd_sig_draw_indexed) { _ = (*(*p).cmd_sig_draw_indexed).Release() }
        if !raw.IsNull((*p).cmd_sig_draw) { _ = (*(*p).cmd_sig_draw).Release() }
        if !raw.IsNull((*p).nw_indirect_buf) { _ = (*(*p).nw_indirect_buf).Release() }
        if !raw.IsNull((*p).zero_buf) { _ = (*(*p).zero_buf).Release() }
        if (*p).fence_event != 0 { _ = windows.CloseHandle(raw.FromAddr[void]((*p).fence_event)) }
        if !raw.IsNull((*p).fence) { _ = (*(*p).fence).Release() }
        if !raw.IsNull((*p).cmd_list4) { _ = (*(*p).cmd_list4).Release() }
        if !raw.IsNull((*p).cmd_list) { _ = (*(*p).cmd_list).Release() }
        if !raw.IsNull((*p).cmd_alloc) { _ = (*(*p).cmd_alloc).Release() }
        if !raw.IsNull((*p).info_queue) { _ = (*(*p).info_queue).Release() }
        if !raw.IsNull((*p).queue) { _ = (*(*p).queue).Release() }
        if !raw.IsNull((*p).dev5) { _ = (*(*p).dev5).Release() }
        if !raw.IsNull((*p).dev) { _ = (*(*p).dev).Release() }
        if !raw.IsNull((*p).factory) { _ = (*(*p).factory).Release() }
    }
}

InitZeroBuffer(p: *OpenJobState): bool {
    if Target.os != Os.Windows {
        return false
    }
    unsafe "p.dev, p.queue, p.cmd_alloc, p.cmd_list, p.fence are live" {
        hp_def := DefaultHeapProps(d3d12.D3d12HeapTypeDefault)
        desc := BufferResourceDesc(Cast[u64](DefaultZeroBufBytes), d3d12.D3d12ResourceFlagNone)
        var z_ptr: *void = raw.Null[void]()
        hr := (*(*p).dev).CreateCommittedResource(
            raw.Of(&hp_def),
            d3d12.D3d12HeapFlagNone,
            raw.Of(&desc),
            d3d12.D3d12ResourceStateCommon,
            raw.Null[d3d12.D3d12ClearValue](),
            raw.Of(&d3d12.IidID3D12Resource),
            raw.OfMut(mut z_ptr),
        )
        if hr < 0 || raw.IsNull(z_ptr) {
            (*p).has_err = true
            (*p).err_kind = if hr == HresultOutOfMemory { ErrKind.OutOfDeviceMemory } else { ErrKind.Driver }
            (*p).hr = hr
            (*p).call = CallCreateResource
            return false
        }
        zbuf := raw.PtrCast[void, d3d12.ID3D12Resource](z_ptr)
        (*p).zero_buf = zbuf

        nw_desc := BufferResourceDesc(256, d3d12.D3d12ResourceFlagNone)
        var nw_ptr: *void = raw.Null[void]()
        nwhr := (*(*p).dev).CreateCommittedResource(
            raw.Of(&hp_def),
            d3d12.D3d12HeapFlagNone,
            raw.Of(&nw_desc),
            d3d12.D3d12ResourceStateCommon,
            raw.Null[d3d12.D3d12ClearValue](),
            raw.Of(&d3d12.IidID3D12Resource),
            raw.OfMut(mut nw_ptr),
        )
        if nwhr < 0 || raw.IsNull(nw_ptr) {
            (*p).has_err = true
            (*p).err_kind = if nwhr == HresultOutOfMemory { ErrKind.OutOfDeviceMemory } else { ErrKind.Driver }
            (*p).hr = nwhr
            (*p).call = CallCreateResource
            return false
        }
        (*p).nw_indirect_buf = raw.PtrCast[void, d3d12.ID3D12Resource](nw_ptr)

        hp_up := DefaultHeapProps(d3d12.D3d12HeapTypeUpload)
        var u_ptr: *void = raw.Null[void]()
        uhr := (*(*p).dev).CreateCommittedResource(
            raw.Of(&hp_up),
            d3d12.D3d12HeapFlagNone,
            raw.Of(&desc),
            d3d12.D3d12ResourceStateGenericRead,
            raw.Null[d3d12.D3d12ClearValue](),
            raw.Of(&d3d12.IidID3D12Resource),
            raw.OfMut(mut u_ptr),
        )
        if uhr < 0 || raw.IsNull(u_ptr) {
            (*p).has_err = true
            (*p).err_kind = if uhr == HresultOutOfMemory { ErrKind.OutOfDeviceMemory } else { ErrKind.Driver }
            (*p).hr = uhr
            (*p).call = CallCreateResource
            return false
        }
        ubuf := raw.PtrCast[void, d3d12.ID3D12Resource](u_ptr)
        var mp: *void = raw.Null[void]()
        mhr := (*ubuf).Map(0, raw.Null[d3d12.D3d12Range](), raw.OfMut(mut mp))
        if mhr < 0 || raw.IsNull(mp) {
            _ = (*ubuf).Release()
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = mhr
            (*p).call = CallMap
            return false
        }
        raw.Fill(raw.PtrCast[void, u8](mp), 0, DefaultZeroBufBytes)
        empty_r := Zero[d3d12.D3d12Range]()
        (*ubuf).Unmap(0, raw.Of(&empty_r))

        // Copy zero upload buffer -> zero_buf and transition zero_buf to COPY_SOURCE.
        rhr1 := (*(*p).cmd_alloc).Reset()
        if rhr1 < 0 {
            _ = (*ubuf).Release()
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = rhr1
            (*p).call = CallExecuteCommandLists
            return false
        }
        rhr2 := (*(*p).cmd_list).Reset((*p).cmd_alloc, raw.Null[d3d12.ID3D12PipelineState]())
        if rhr2 < 0 {
            _ = (*ubuf).Release()
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = rhr2
            (*p).call = CallExecuteCommandLists
            return false
        }
        (*(*p).cmd_list).CopyBufferRegion(zbuf, 0, ubuf, 0, Cast[u64](DefaultZeroBufBytes))
        EmitTransition(
            (*p).cmd_list,
            zbuf,
            D3d12AllSubresources,
            d3d12.D3d12ResourceStateCopyDest,
            d3d12.D3d12ResourceStateCopySource,
        )
        chr := (*(*p).cmd_list).Close()
        if chr < 0 {
            _ = (*ubuf).Release()
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = chr
            (*p).call = CallExecuteCommandLists
            return false
        }
        var lists: [1]*d3d12.ID3D12CommandList = [raw.PtrCast[
            d3d12.ID3D12GraphicsCommandList,
            d3d12.ID3D12CommandList,
        ]((*p).cmd_list)]
        (*(*p).queue).ExecuteCommandLists(1, raw.Of(&lists[0]))
        shr := (*(*p).queue).Signal((*p).fence, 1)
        if shr < 0 {
            _ = (*ubuf).Release()
            (*p).has_err = true
            (*p).err_kind = if IsDeviceLostHr(shr) { LossKindFromHr(shr) } else { ErrKind.Driver }
            (*p).hr = shr
            (*p).call = CallSignal
            return false
        }
        if (*(*p).fence).GetCompletedValue() < 1 {
            ev := raw.FromAddr[void]((*p).fence_event)
            _ = windows.ResetEvent(ev)
            ehr := (*(*p).fence).SetEventOnCompletion(1, ev)
            if ehr < 0 {
                _ = (*ubuf).Release()
                (*p).has_err = true
                (*p).err_kind = if IsDeviceLostHr(ehr) { LossKindFromHr(ehr) } else { ErrKind.Driver }
                (*p).hr = ehr
                (*p).call = CallSignal
                return false
            }
            _ = windows.WaitForSingleObject(ev, 0xFFFFFFFF)
        }
        _ = (*ubuf).Release()
    }
    return true
}

OpenDeviceJob(addr: uint): uint {
    if Target.os != Os.Windows {
        return addr
    }
    unsafe "addr points to live OpenJobState on caller frame" {
        p := raw.FromAddr[OpenJobState](addr)
        fac_flags: windows.Uint = if (*p).opts.debug != DebugModeOff { DxgiCreateFactoryDebug } else { 0 }
        var fac_ptr: *void = raw.Null[void]()
        var fhr := dxgi.CreateDXGIFactory2(
            fac_flags,
            raw.Of(&dxgi.IidIdxgiFactory6),
            raw.OfMut(mut fac_ptr),
        )
        if (fhr < 0 || raw.IsNull(fac_ptr)) && fac_flags != 0 {
            fhr = dxgi.CreateDXGIFactory2(0, raw.Of(&dxgi.IidIdxgiFactory6), raw.OfMut(mut fac_ptr))
        }
        if fhr < 0 || raw.IsNull(fac_ptr) {
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = fhr
            (*p).call = CallCreateFactory
            return addr
        }
        fac := raw.PtrCast[void, dxgi.IdxgiFactory6](fac_ptr)
        (*p).factory = fac

        var tearing: windows.Bool = 0
        if (*fac).CheckFeatureSupport(
            dxgi.DxgiFeaturePresentAllowTearing,
            raw.PtrCast[windows.Bool, void](raw.OfMut(mut tearing)),
            Cast[windows.Uint](SizeOf[windows.Bool]()),
        ) >= 0 {
            (*p).tearing_ok = tearing != 0
        }

        dxgi_sl := raw.Slice((*p).dxgi_ptr, (*p).dxgi_len)
        guar_sl := raw.Slice((*p).guar_ptr, (*p).guar_len)

        var chosen_dev := raw.Null[d3d12.ID3D12Device]()
        var found := false
        var missing_feat: ?ErrKind = none
        if (*p).opts.has_luid {
            var ad_ptr: *void = raw.Null[void]()
            luid := UnpackLuid((*p).opts.target_luid)
            if (*fac).EnumAdapterByLuid(
                luid,
                raw.Of(&dxgi.IidIdxgiAdapter1),
                raw.OfMut(mut ad_ptr),
            ) >= 0 && !raw.IsNull(ad_ptr) {
                ad := raw.PtrCast[void, dxgi.IdxgiAdapter1](ad_ptr)
                found = TryCreateDeviceOnAdapter(
                    ad,
                    &(*p).opts,
                    dxgi_sl,
                    guar_sl,
                    mut chosen_dev,
                    mut (*p).caps,
                    mut (*p).ad_rec,
                    mut missing_feat,
                )
                _ = (*ad).Release()
            }
        } else if (*p).opts.software {
            var warp_ptr: *void = raw.Null[void]()
            if (*fac).EnumWarpAdapter(
                raw.Of(&dxgi.IidIdxgiAdapter1),
                raw.OfMut(mut warp_ptr),
            ) >= 0 && !raw.IsNull(warp_ptr) {
                wad := raw.PtrCast[void, dxgi.IdxgiAdapter1](warp_ptr)
                found = TryCreateDeviceOnAdapter(
                    wad,
                    &(*p).opts,
                    dxgi_sl,
                    guar_sl,
                    mut chosen_dev,
                    mut (*p).caps,
                    mut (*p).ad_rec,
                    mut missing_feat,
                )
                _ = (*wad).Release()
            }
        } else {
            pref := if (*p).opts.power == 1 {
                dxgi.DxgiGpuPreferenceHighPerformance
            } else if (*p).opts.power == 2 {
                dxgi.DxgiGpuPreferenceMinimumPower
            } else {
                dxgi.DxgiGpuPreferenceUnspecified
            }
            var idx: windows.Uint = 0
            for {
                var ad_ptr: *void = raw.Null[void]()
                if (*fac).EnumAdapterByGpuPreference(
                    idx,
                    pref,
                    raw.Of(&dxgi.IidIdxgiAdapter1),
                    raw.OfMut(mut ad_ptr),
                ) < 0 || raw.IsNull(ad_ptr) {
                    break
                }
                ad := raw.PtrCast[void, dxgi.IdxgiAdapter1](ad_ptr)
                var desc := Zero[dxgi.DxgiAdapterDesc1]()
                _ = (*ad).GetDesc1(raw.OfMut(mut desc))
                if (desc.flags & dxgi.DxgiAdapterFlagSoftware) == 0 {
                    if TryCreateDeviceOnAdapter(
                        ad,
                        &(*p).opts,
                        dxgi_sl,
                        guar_sl,
                        mut chosen_dev,
                        mut (*p).caps,
                        mut (*p).ad_rec,
                        mut missing_feat,
                    ) {
                        found = true
                        _ = (*ad).Release()
                        break
                    }
                }
                _ = (*ad).Release()
                idx += 1
            }
            if !found {
                var warp_ptr: *void = raw.Null[void]()
                if (*fac).EnumWarpAdapter(
                    raw.Of(&dxgi.IidIdxgiAdapter1),
                    raw.OfMut(mut warp_ptr),
                ) >= 0 && !raw.IsNull(warp_ptr) {
                    wad := raw.PtrCast[void, dxgi.IdxgiAdapter1](warp_ptr)
                    found = TryCreateDeviceOnAdapter(
                        wad,
                        &(*p).opts,
                        dxgi_sl,
                        guar_sl,
                        mut chosen_dev,
                        mut (*p).caps,
                        mut (*p).ad_rec,
                        mut missing_feat,
                    )
                    _ = (*wad).Release()
                }
            }
        }
        if !found || raw.IsNull(chosen_dev) {
            CleanupOpenPartial(p)
            (*p).has_err = true
            (*p).err_kind = match missing_feat {
                some(k) { k }
                none { ErrKind.NoAdapter }
            }
            (*p).hr = 0
            (*p).call = CallCreateDevice
            return addr
        }
        (*p).dev = chosen_dev
        (*p).info_queue = SetupInfoQueue(chosen_dev, (*p).opts.debug)

        var qdesc := Zero[d3d12.D3d12CommandQueueDesc]()
        qdesc.type_ = d3d12.D3d12CommandListTypeDirect
        var q_ptr: *void = raw.Null[void]()
        qhr := (*chosen_dev).CreateCommandQueue(
            raw.Of(&qdesc),
            raw.Of(&d3d12.IidID3D12CommandQueue),
            raw.OfMut(mut q_ptr),
        )
        if qhr < 0 || raw.IsNull(q_ptr) {
            CleanupOpenPartial(p)
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = qhr
            (*p).call = CallCreateDevice
            return addr
        }
        (*p).queue = raw.PtrCast[void, d3d12.ID3D12CommandQueue](q_ptr)

        var ca_ptr: *void = raw.Null[void]()
        ahr := (*chosen_dev).CreateCommandAllocator(
            d3d12.D3d12CommandListTypeDirect,
            raw.Of(&d3d12.IidID3D12CommandAllocator),
            raw.OfMut(mut ca_ptr),
        )
        if ahr < 0 || raw.IsNull(ca_ptr) {
            CleanupOpenPartial(p)
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = ahr
            (*p).call = CallCreateDevice
            return addr
        }
        (*p).cmd_alloc = raw.PtrCast[void, d3d12.ID3D12CommandAllocator](ca_ptr)

        var cl_ptr: *void = raw.Null[void]()
        lhr := (*chosen_dev).CreateCommandList(
            0,
            d3d12.D3d12CommandListTypeDirect,
            (*p).cmd_alloc,
            raw.Null[d3d12.ID3D12PipelineState](),
            raw.Of(&d3d12.IidID3D12GraphicsCommandList),
            raw.OfMut(mut cl_ptr),
        )
        if lhr < 0 || raw.IsNull(cl_ptr) {
            CleanupOpenPartial(p)
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = lhr
            (*p).call = CallCreateDevice
            return addr
        }
        cl := raw.PtrCast[void, d3d12.ID3D12GraphicsCommandList](cl_ptr)
        _ = (*cl).Close()
        (*p).cmd_list = cl
        if (*p).ad_rec.ray_query {
            if !AcquireRayInterfaces(chosen_dev, cl, mut (*p).dev5, mut (*p).cmd_list4) {
                (*p).ad_rec.ray_query = false
                if (*p).opts.req_ray_query {
                    CleanupOpenPartial(p)
                    (*p).has_err = true
                    (*p).err_kind = ErrKind.MissingRayQuery
                    (*p).hr = 0
                    (*p).call = CallCreateDevice
                    return addr
                }
            }
        }

        var fn_ptr: *void = raw.Null[void]()
        fnhr := (*chosen_dev).CreateFence(
            0,
            d3d12.D3d12FenceFlagNone,
            raw.Of(&d3d12.IidID3D12Fence),
            raw.OfMut(mut fn_ptr),
        )
        if fnhr < 0 || raw.IsNull(fn_ptr) {
            CleanupOpenPartial(p)
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = fnhr
            (*p).call = CallCreateDevice
            return addr
        }
        (*p).fence = raw.PtrCast[void, d3d12.ID3D12Fence](fn_ptr)

        ev := windows.CreateEventW(
            raw.Null[windows.SecurityAttributes](),
            1,
            0,
            raw.Null[windows.Wchar](),
        )
        if raw.IsNull(ev) {
            CleanupOpenPartial(p)
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = 0
            (*p).call = CallCreateDevice
            return addr
        }
        (*p).fence_event = raw.Addr(ev)

        if !InitZeroBuffer(p) {
            CleanupOpenPartial(p)
            return addr
        }
        (*p).cmd_sig_draw = MakeCmdSig(chosen_dev, d3d12.D3d12IndirectArgumentTypeDraw, 16)
        (*p).cmd_sig_draw_indexed = MakeCmdSig(
            chosen_dev,
            d3d12.D3d12IndirectArgumentTypeDrawIndexed,
            20,
        )
        (*p).cmd_sig_dispatch = MakeCmdSig(chosen_dev, d3d12.D3d12IndirectArgumentTypeDispatch, 12)
        if raw.IsNull((*p).cmd_sig_draw) || raw.IsNull((*p).cmd_sig_draw_indexed) || raw.IsNull((*p).cmd_sig_dispatch) {
            CleanupOpenPartial(p)
            (*p).has_err = true
            (*p).err_kind = ErrKind.Driver
            (*p).hr = 0
            (*p).call = CallCreateDevice
            return addr
        }
    }
    return addr
}

/// Opens a Direct3D 12 device, checking requirements and format capabilities.
export Open(
    heap: &Heap,
    io: Io,
    opts: OpenOptions,
    format_dxgi_triples: []u32,
    format_guaranteed: []FormatRowCaps,
): Error!(dev: Device, info: AdapterInfo, caps: [44]FormatRowCaps) from heap {
    if Target.os != Os.Windows {
        fail Unsupported
    }
    if !dl.Present(io, dxgi.CreateDXGIFactory2) || !dl.Present(io, d3d12.D3D12CreateDevice) {
        fail Unsupported
    }
    try RefuseAbsentFeatures(&opts)
    if opts.debug != DebugModeOff {
        _ = try EnableDebugLayer(io, opts.debug == DebugModeStrict)
    }

    var job := OpenJobState(
        opts,
        dxgi_ptr: raw.Data(format_dxgi_triples),
        dxgi_len: format_dxgi_triples.Len(),
        guar_ptr: raw.Data(format_guaranteed),
        guar_len: format_guaranteed.Len(),
        err_kind: ErrKind.Unsupported,
        ..zero
    )
    _ = runtime.Blocking(io, raw.Addr(raw.OfMut(mut job)), OpenDeviceJob) else e {
        CleanupOpenPartial(raw.OfMut(mut job))
        fail e
    }
    if job.has_err {
        fail DxFail(kind: job.err_kind, code: i64(job.hr), call: job.call, at: -1)
    }

    a := heap.Alloc()
    var cbv_heap := CreateDescHeap(
        a,
        job.dev,
        d3d12.D3d12DescriptorHeapTypeCbvSrvUav,
        Cast[u64](opts.descriptors),
        true,
    ) else e {
        CleanupOpenPartial(raw.OfMut(mut job))
        fail e
    }
    var smp_heap := CreateDescHeap(
        a,
        job.dev,
        d3d12.D3d12DescriptorHeapTypeSampler,
        2048,
        true,
    ) else e {
        cbv_heap.Close(a)
        CleanupOpenPartial(raw.OfMut(mut job))
        fail e
    }
    var rtv_heap := CreateDescHeap(
        a,
        job.dev,
        d3d12.D3d12DescriptorHeapTypeRtv,
        1024,
        false,
    ) else e {
        smp_heap.Close(a)
        cbv_heap.Close(a)
        CleanupOpenPartial(raw.OfMut(mut job))
        fail e
    }
    var dsv_heap := CreateDescHeap(
        a,
        job.dev,
        d3d12.D3d12DescriptorHeapTypeDsv,
        256,
        false,
    ) else e {
        rtv_heap.Close(a)
        smp_heap.Close(a)
        cbv_heap.Close(a)
        CleanupOpenPartial(raw.OfMut(mut job))
        fail e
    }
    // Reserve slot 0 on CPU RTV/DSV heaps for scratch zeroing clears.
    _ = rtv_heap.AllocRange(a, 1)
    _ = dsv_heap.AllocRange(a, 1)

    cmd_allocs := NewCmdAllocs(a, job.cmd_alloc) else e {
        dsv_heap.Close(a)
        rtv_heap.Close(a)
        smp_heap.Close(a)
        cbv_heap.Close(a)
        CleanupOpenPartial(raw.OfMut(mut job))
        fail e
    }

    (
        ptr: name_ptr,
        len: name_len,
        text: name,
    ) := Utf16ZToHeapStr(a, &job.ad_rec.desc_utf16) else e {
        dsv_heap.Close(a)
        rtv_heap.Close(a)
        smp_heap.Close(a)
        cbv_heap.Close(a)
        cmd_allocs.Free(a)
        CleanupOpenPartial(raw.OfMut(mut job))
        fail e
    }

    var dev := Device(
        heap,
        factory: job.factory,
        dev: job.dev,
        dev5: job.dev5,
        queue: job.queue,
        info_queue: job.info_queue,
        cmd_list: job.cmd_list,
        cmd_list4: job.cmd_list4,
        cmd_allocs,
        fence: job.fence,
        fence_event: job.fence_event,
        debug_mode: opts.debug,
        frames_in_flight: opts.frames_in_flight,
        tearing_ok: job.tearing_ok,
        ray_query: job.ad_rec.ray_query,
        loss_reason: ErrKind.DeviceLostUnknown,
        last_submitted: 1,
        cbv_srv_uav_heap: cbv_heap,
        sampler_heap: smp_heap,
        rtv_heap,
        dsv_heap,
        sampler_cache: HeapList[SamplerCacheEntry].New(a),
        buf_heaps: HeapList[PlacedHeap].New(a),
        zero_buf: job.zero_buf,
        zero_buf_size: Cast[u64](DefaultZeroBufBytes),
        nw_indirect_buf: job.nw_indirect_buf,
        cmd_sig_draw: job.cmd_sig_draw,
        cmd_sig_draw_indexed: job.cmd_sig_draw_indexed,
        cmd_sig_dispatch: job.cmd_sig_dispatch,
        upload_chunks: HeapList[UploadChunk].New(a),
        cur_upload_idx: -1,
        staging_bufs: HeapList[StagingBuf].New(a),
        pending_zeros: HeapList[PendingZero].New(a),
        pending_uploads: HeapList[PendingUploadCopy].New(a),
        accel_geoms: HeapList[d3d12.D3d12RaytracingGeometryDesc].New(a),
        msgs: HeapList[StoredMsg].New(a),
        msg_bytes: HeapList[u8].New(a),
        name_ptr,
        name_len,
        ..zero
    )
    _ = dev.DrainInfoQueue()

    info := AdapterInfo(
        luid: job.ad_rec.luid,
        name,
        vendor: job.ad_rec.vendor,
        device: job.ad_rec.device,
        is_software: job.ad_rec.is_software,
        max_texture_size: MaxTexDim,
        max_texture_size_3d: MaxTexDim3D,
        max_buffer_size: job.ad_rec.max_buffer_size,
        wave_ops: job.ad_rec.wave_ops,
        wave_min: job.ad_rec.wave_min,
        wave_max: job.ad_rec.wave_max,
        shader_f16: job.ad_rec.shader_f16,
        ray_query: job.ad_rec.ray_query,
        versions: job.ad_rec.versions,
    )
    return (dev, info, caps: job.caps)
}

struct CloseComArgs {
    factory: *dxgi.IdxgiFactory6
    dev: *d3d12.ID3D12Device
    dev5: *d3d12.ID3D12Device5
    queue: *d3d12.ID3D12CommandQueue
    info_queue: *d3d12.ID3D12InfoQueue
    cmd_list: *d3d12.ID3D12GraphicsCommandList
    cmd_list4: *d3d12.ID3D12GraphicsCommandList4
    fence: *d3d12.ID3D12Fence
    fence_event: uint
    zero_buf: *d3d12.ID3D12Resource
    nw_indirect_buf: *d3d12.ID3D12Resource
    cmd_sig_draw: *d3d12.ID3D12CommandSignature
    cmd_sig_draw_indexed: *d3d12.ID3D12CommandSignature
    cmd_sig_dispatch: *d3d12.ID3D12CommandSignature
}

CloseComSys(arg: *u8) {
    if Target.os != Os.Windows {
        return
    }
    unsafe "arg points to live CloseComArgs" {
        p := raw.PtrCast[u8, CloseComArgs](arg)
        if !raw.IsNull((*p).cmd_sig_dispatch) { _ = (*(*p).cmd_sig_dispatch).Release() }
        if !raw.IsNull((*p).cmd_sig_draw_indexed) { _ = (*(*p).cmd_sig_draw_indexed).Release() }
        if !raw.IsNull((*p).cmd_sig_draw) { _ = (*(*p).cmd_sig_draw).Release() }
        if !raw.IsNull((*p).nw_indirect_buf) { _ = (*(*p).nw_indirect_buf).Release() }
        if !raw.IsNull((*p).zero_buf) { _ = (*(*p).zero_buf).Release() }
        if (*p).fence_event != 0 { _ = windows.CloseHandle(raw.FromAddr[void]((*p).fence_event)) }
        if !raw.IsNull((*p).fence) { _ = (*(*p).fence).Release() }
        if !raw.IsNull((*p).cmd_list4) { _ = (*(*p).cmd_list4).Release() }
        if !raw.IsNull((*p).cmd_list) { _ = (*(*p).cmd_list).Release() }
        if !raw.IsNull((*p).info_queue) { _ = (*(*p).info_queue).Release() }
        if !raw.IsNull((*p).queue) { _ = (*(*p).queue).Release() }
        if !raw.IsNull((*p).dev5) { _ = (*(*p).dev5).Release() }
        if !raw.IsNull((*p).dev) { _ = (*(*p).dev).Release() }
        if !raw.IsNull((*p).factory) { _ = (*(*p).factory).Release() }
    }
}

ReleaseCmdAllocSys(arg: *u8) {
    if Target.os != Os.Windows {
        return
    }
    unsafe "arg points to *ID3D12CommandAllocator" {
        pp := raw.PtrCast[u8, *d3d12.ID3D12CommandAllocator](arg)
        ca := raw.Read(pp)
        if !raw.IsNull(ca) {
            _ = (*ca).Release()
        }
    }
}

/// Releases every D3D12/DXGI resource, heap, and command object owned by self.
export Device.Close(self) {
    if Target.os != Os.Windows {
        Device(
            heap, cmd_allocs,
            cbv_srv_uav_heap, sampler_heap, rtv_heap, dsv_heap,
            sampler_cache, buf_heaps, upload_chunks, staging_bufs,
            pending_zeros, pending_uploads, accel_geoms, msgs, msg_bytes,
            ..
        ) := self
        a := heap.Alloc()
        cbv_srv_uav_heap.Close(a)
        sampler_heap.Close(a)
        rtv_heap.Close(a)
        dsv_heap.Close(a)
        cmd_allocs.Free(a)
        sampler_cache.Free(a)
        buf_heaps.Free(a)
        upload_chunks.Free(a)
        staging_bufs.Free(a)
        pending_zeros.Free(a)
        pending_uploads.Free(a)
        accel_geoms.Free(a)
        msgs.Free(a)
        msg_bytes.Free(a)
        return
    }
    Device(
        heap,
        factory,
        dev,
        dev5,
        queue,
        info_queue,
        cmd_list,
        cmd_list4,
        cmd_allocs: cmd_allocs0,
        fence,
        fence_event,
        cbv_srv_uav_heap,
        sampler_heap,
        rtv_heap,
        dsv_heap,
        sampler_cache,
        buf_heaps: buf_heaps0,
        zero_buf,
        nw_indirect_buf,
        cmd_sig_draw,
        cmd_sig_draw_indexed,
        cmd_sig_dispatch,
        upload_chunks: upload_chunks0,
        staging_bufs: staging_bufs0,
        pending_zeros,
        pending_uploads,
        accel_geoms,
        msgs,
        msg_bytes,
        name_ptr,
        name_len,
        ..
    ) := self

    a := heap.Alloc()
    if name_len > 0 && !raw.IsNull(name_ptr) {
        unsafe "name_ptr was allocated on a by Utf16ZToHeapStr with name_len bytes" {
            a.FreeBytes(name_ptr, name_len, 1)
        }
    }
    pending_zeros.Free(a)
    pending_uploads.Free(a)
    accel_geoms.Free(a)
    msgs.Free(a)
    msg_bytes.Free(a)
    sampler_cache.Free(a)

    var upload_chunks := upload_chunks0
    for uc := upload_chunks.Pop() {
        ReleaseResPtr(uc.res, true)
    }
    upload_chunks.FreeEmpty(a)

    var staging_bufs := staging_bufs0
    for sb := staging_bufs.Pop() {
        ReleaseResPtr(sb.res, true)
    }
    staging_bufs.FreeEmpty(a)

    var buf_heaps := buf_heaps0
    for PlacedHeap(heap: hp, alloc_nh, ..) := buf_heaps.Pop() {
        salloc := FreeRec[SpanAllocator](a, alloc_nh)
        salloc.FreeAll(a)
        ReleaseHeapPtr(hp)
    }
    buf_heaps.FreeEmpty(a)

    var cmd_allocs := cmd_allocs0
    for ca := cmd_allocs.Pop() {
        var captr := ca.alloc
        SysRun(mut captr, ReleaseCmdAllocSys)
    }
    cmd_allocs.FreeEmpty(a)

    cbv_srv_uav_heap.Close(a)
    sampler_heap.Close(a)
    rtv_heap.Close(a)
    dsv_heap.Close(a)

    var args := CloseComArgs(
        factory,
        dev,
        dev5,
        queue,
        info_queue,
        cmd_list,
        cmd_list4,
        fence,
        fence_event,
        zero_buf,
        nw_indirect_buf,
        cmd_sig_draw,
        cmd_sig_draw_indexed,
        cmd_sig_dispatch,
    )
    SysRun(mut args, CloseComSys)
}
