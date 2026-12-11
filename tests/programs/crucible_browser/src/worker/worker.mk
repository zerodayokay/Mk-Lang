// Confined content worker: hardens process via kits/sandbox, fetches Brotli JSON + images over H2C,
// decompresses Brotli, decodes JPEG/GIF/WebP via kits/image, writes to TileShm, and dispatches Boxes across tasks.

import image
import sandbox
import std.compress
import std.http
import std.runtime
import std.url
import src.model
import src.shm

export struct TileDesc {
    export asset_id: int
    export slot: int
    export kind_code: u64
    export z_order: int
    export width: int
    export height: int
    export frames: int
    export pixel_len: int
}

// ConfigureSandbox exercises cross-platform sandbox policy construction and applies safe
// process-hardening mitigations on the current OS without blocking H2C loopback or PGO flush.
export ConfigureSandbox(a: &Arena, io: Io): u64 {
    var sig: u64 = 0x517CC1B7_27220A95

    // Seccomp BPF compilation check (validates x86_64/arm64 syscall filters).
    var sc := sandbox.MinimalComputeSeccomp(a, 1).Must()
    insns := sc.Build(a).Must()
    bpf := sandbox.SerializeBpf(a, insns).Must()
    sig = model.FnvBytes(sig, bpf)

    // Landlock ruleset serialization check.
    var ll := sandbox.NewLandlockRuleset(a, sandbox.LandlockFsReadOnly, sandbox.LandlockNetConnectTcp)
    ll.AllowNetPort(443, sandbox.LandlockNetConnectTcp).Must()
    lattr := sandbox.SerializeRulesetAttr(a, sandbox.LandlockFsReadOnly, sandbox.LandlockNetConnectTcp, 4).Must()
    sig = model.FnvBytes(sig, lattr)

    // Live Windows Job, Restricted Token, and Process Mitigation policies.
    if Target.os == Os.Windows {
        sandbox.ApplyHardenedImageAndExtensionMitigations(io).Must()
        sandbox.ApplyMitigationPolicy(io, sandbox.PolicyFontDisable, sandbox.FontDisableNonSystem).Must()
        lim := sandbox.DefaultWorkerJobLimits()
        var job := sandbox.CreateJob(a, io, "", lim).Must()
        q := job.QueryLimits(a, io).Must()
        sig = model.FnvMix64(sig, Cast[u64](q.active_process_limit))
        _ = job.Close(io)

        var tok := sandbox.CreateRestrictedToken(
            io,
            sandbox.TokenDisableMaxPrivilege | sandbox.TokenLua,
            sandbox.IntegrityLow,
            true,
        ).Must()
        sig = model.FnvMix64(sig, if tok.is_restricted { 1 } else { 0 })
        _ = tok.Close(io)
    }
    return sig
}

FetchUrl(c: &http.Client, a: &Arena, io: Io, raw_url: str into a): http.Reply from a {
    u := url.Parse(a, raw_url, none).Must()
    var hdrs: [1]http.Header = [http.Header(name: "x-worker", value: "crucible")]
    req := http.ClientRequest(method: "GET", url: &u, headers: hdrs[..], body: "".AsBytes())
    return c.Fetch(a, io, &req).Must()
}

BuildPathUrl(a: &Arena, base_port: int, path: str): str from a {
    var t := Text.New(a)
    var w := t.Writer()
    Print(mut w, "http://127.0.0.1:{p}{path}", (p: base_port, path: path)) else {}
    return t.Done()
}

DecodeTileTask(
    c: &http.Client,
    h: &Heap,
    io: Io,
    base_port: int,
    entry: model.AssetEntry,
    slot: int,
    z_order: int,
    tile_shm: &shm.TileShm,
    ch: &Chan[Box[TileDesc]],
) {
    var a := Arena.New(h).Must()
    defer a.Free()

    _ = runtime.YieldIfNeeded(io) else {}
    full_url := BuildPathUrl(&a, base_port, entry.path)
    rep := FetchUrl(c, &a, io, full_url)
    if rep.status != 200 {
        Panic("crucible_browser: worker asset fetch status != 200")
    }

    var img_w := 0
    var img_h := 0
    var frames := 1
    var kcode: u64 = 1
    var pixels := rep.body[0..0]

    if entry.kind == "jpeg" {
        im := image.DecodeJpeg(&a, rep.body, image.DefaultLimits).Must()
        img_w = im.width
        img_h = im.height
        pixels = im.data
        kcode = 1
    } else if entry.kind == "gif" {
        anim := image.DecodeGifAnimation(&a, rep.body, image.DefaultLimits).Must()
        im := image.DecodeGif(&a, rep.body, image.DefaultLimits).Must()
        img_w = im.width
        img_h = im.height
        frames = anim.frames.Len()
        pixels = anim.frames[frames - 1].image.data
        kcode = 2
    } else {
        im := image.Decode(&a, rep.body, image.DefaultLimits).Must()
        im2 := image.DecodeWebp(&a, rep.body, image.DefaultLimits).Must()
        _ = im
        img_w = im2.width
        img_h = im2.height
        pixels = im2.data
        kcode = 3
    }

    tile_shm.WriteSealedTile(&a, io, slot, img_w, img_h, pixels).Must()
    desc := TileDesc(
        asset_id: entry.id,
        slot: slot,
        kind_code: kcode,
        z_order: z_order,
        width: img_w,
        height: img_h,
        frames: frames,
        pixel_len: pixels.Len(),
    )
    b := Box[TileDesc].New(h.Alloc(), desc).Must()
    ch.Send(io, b) else {
        Panic("crucible_browser: tile channel closed unexpectedly")
    }
}

export RunWorkers(
    sys: &System,
    port: int,
    tile_shm: &shm.TileShm,
    ch: &Chan[Box[TileDesc]],
    out_manifest_hash: mut u64,
    out_sandbox_hash: mut u64,
) {
    var a := Arena.New(sys.heap).Must()
    defer a.Free()

    *out_sandbox_hash = ConfigureSandbox(&a, sys.io)

    var lim := http.DefaultClientLimits
    lim.h2c = true
    lim.decoders = http.DefaultDecoders
    var client := http.Client.New(sys.heap, lim)
    defer client.Close()

    // 1. Fetch auto-decoded Brotli JSON (/manifest.br).
    r_auto := FetchUrl(&client, &a, sys.io, BuildPathUrl(&a, port, "/manifest.br"))
    if r_auto.status != 200 {
        Panic("crucible_browser: /manifest.br status != 200")
    }
    var json_txt := Text.New(&a)
    var json_w := json_txt.Writer()
    json_w.Bytes(r_auto.body).Must()
    json_w.Flush().Must()
    json_str := json_txt.Done()

    // 2. Fetch raw Brotli stream (/manifest-raw.br) and decode via BOTH BrotliDecoder.Reader and compress.Brotli.
    r_raw := FetchUrl(&client, &a, sys.io, BuildPathUrl(&a, port, "/manifest-raw.br"))
    var dec := compress.BrotliDecoder.New(&a)
    var src_r := Reader.Of(r_raw.body)
    var dr_buf: [64]u8 = [0; 64]
    var br_reader := dec.Reader(mut src_r, mut dr_buf[..])
    var out_buf: [1024]u8 = [0; 1024]
    dec_n := br_reader.ReadAll(mut out_buf[..]).Must()
    if dec_n != r_auto.body.Len() {
        Panic("crucible_browser: BrotliDecoder length mismatch")
    }
    oneshot := compress.Brotli(&a, r_raw.body, 8192).Must()
    if oneshot.Len() != dec_n {
        Panic("crucible_browser: compress.Brotli length mismatch")
    }
    if dec.Cause().IsSome() {
        Panic("crucible_browser: unexpected BrotliDecoder error")
    }

    manifest := model.SceneManifest.ParseJson(&a, json_str).Must()
    if manifest.scene_id != 42 || manifest.entries.Len() != 3 {
        Panic("crucible_browser: manifest parse mismatch")
    }
    var mh: u64 = Cast[u64](manifest.scene_id)
    if cc := manifest.cache_control {
        mh = model.FnvBytes(mh, cc.AsBytes())
    }
    for e in manifest.entries {
        mh = model.FnvMix64(mh, Cast[u64](e.id))
        mh = model.FnvBytes(mh, e.path.AsBytes())
        if occ := e.cache_control {
            mh = model.FnvBytes(mh, occ.AsBytes())
        }
    }
    *out_manifest_hash = mh

    // Spawn worker fetch+decode tasks in parallel feeding Box[TileDesc] to compositor across carriers.
    scope ws := sys.io.Scope() {
        for idx in 0..manifest.entries.Len() {
            entry := manifest.entries[idx]
            z := 30 - idx * 10
            ws.go DecodeTileTask(&client, sys.heap, sys.io, port, entry, idx, z, tile_shm, ch)
        }
        // Also emit extra duplicate layer passes (6 total tiles) so compositor's SmallList spills past inline cap 4.
        for extra in 0..3 {
            entry := manifest.entries[extra]
            z := 5 + extra * 15
            ws.go DecodeTileTask(&client, sys.heap, sys.io, port, entry, 3 + extra, z, tile_shm, ch)
        }
    }
}
