// Why: the compositor needs the final pixels and frame count for each asset.
// What: ConfigureSandbox and RunWorkers for the browser integration program.
// How: fetch the manifest and images over HTTP/2, read GIF displays in one
// pass, then publish each tile and send its descriptor to the compositor.

import image
import sandbox
import std.compress
import std.http
import pixels = std.image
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
    var ll := sandbox.NewLandlockRuleset(
        a,
        sandbox.LandlockFsReadOnly,
        sandbox.LandlockNetConnectTcp,
    )
    ll.AllowNetPort(443, sandbox.LandlockNetConnectTcp).Must()
    lattr := sandbox.SerializeRulesetAttr(
        a,
        sandbox.LandlockFsReadOnly,
        sandbox.LandlockNetConnectTcp,
        4,
    ).Must()
    sig = model.FnvBytes(sig, lattr)

    // Live Windows Job, Restricted Token, and Process Mitigation policies.
    if Target.os == Os.Windows {
        sandbox.ApplyHardenedImageAndExtensionMitigations(io).Must()
        sandbox.ApplyMitigationPolicy(
            io,
            sandbox.PolicyFontDisable,
            sandbox.FontDisableNonSystem,
        ).Must()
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
    Print(mut w, "http://127.0.0.1:{p}{path}", (p: base_port, path)) else {}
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

    var desc := TileDesc(asset_id: entry.id, slot, z_order, frames: 1, ..zero)
    if entry.kind == "jpeg" {
        pic := image.DecodeJpeg(&a, rep.body, image.DefaultLimits).Must()
        desc.kind_code = 1
        StoreTile(&a, io, tile_shm, mut desc, &pic)
    } else if entry.kind == "gif" {
        // The compositor uses the final display and the number of frames.
        // Read the compressed data once and keep just the working canvases.
        var reader := image.FrameReader.New(&a, rep.body, image.DefaultLimits).Must()
        desc.kind_code = 2
        desc.frames = 0
        for reader.Next().Must().IsSome() {
            desc.frames += 1
        }
        last := reader.Current().Must()
        StoreTile(&a, io, tile_shm, mut desc, &last.image)
    } else {
        pic := image.Decode(&a, rep.body, image.DefaultLimits).Must()
        desc.kind_code = 3
        StoreTile(&a, io, tile_shm, mut desc, &pic)
    }

    b := Box[TileDesc].New(h.Alloc(), desc).Must()
    ch.Send(io, b) else {
        Panic("crucible_browser: tile channel closed unexpectedly")
    }
}

StoreTile(a: &Arena, io: Io, tiles: &shm.TileShm, desc: mut TileDesc, pic: &pixels.Image) {
    desc.width = pic.width
    desc.height = pic.height
    desc.pixel_len = pic.data.Len()
    tiles.WriteSealedTile(a, io, desc.slot, pic.width, pic.height, pic.data).Must()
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
