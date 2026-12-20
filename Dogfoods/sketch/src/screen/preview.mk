// Why: a user can cancel a preview between recording and presentation.
// The next document must still open on the same window.
// What: a disposable first frame for the script runner's --discard mode.
// How: clear an image, cancel both the recording and the image, check
// that a new acquisition requires a resize, then release the entire
// preview device. The real viewer reuses the same native window.

import std.gpu
import std.window

/// Records an unsubmitted preview, then checks the lost-image transition.
/// Errors are those of opening a device and recording a frame. O(1) frames.
export Discard(heap: &Heap, io: Io, win: &window.Window, o: ViewOptions): gpu.Error!bool {
    var opts := gpu.DefaultDeviceOptions
    opts.backend = o.backend
    opts.software = o.software
    opts.debug = o.debug
    var dev := try gpu.Open(heap, io, opts)
    defer dev.Abandon(io)
    var cfg := gpu.DefaultSwapchainOptions
    cfg.format = gpu.TextureFormat.Bgra8Unorm
    cfg.mode = o.mode
    var sc := try dev.NewSwapchain(io, win, cfg)
    defer sc.Close(io, mut dev)
    info := dev.SwapchainInfo(&sc)
    if info.width < 1 || info.height < 1 || info.images < 1 { return false }
    match try dev.Acquire(io, mut sc) {
        .Ready(frame) {
            onerr frame.Abandon()
            var enc := try dev.Encoder("discard preview")
            cols := [gpu.ColorAttachment(
                target: frame.View(),
                resolve: none,
                load: gpu.Load.Clear(r: 1.0, g: 1.0, b: 1.0, a: 1.0),
                store: gpu.Store.Store,
            )]
            desc := gpu.PassDesc(colors: cols[..], depth: none, label: "preview")
            var pass := enc.RenderPass(&desc)
            pass.End()
            enc.Abandon()
            frame.Abandon()
        }
        .Hidden | .Outdated { return false }
    }
    match try dev.Acquire(io, mut sc) {
        .Ready(frame) {
            frame.Abandon()
            return false
        }
        .Hidden { return false }
        .Outdated { return true }
    }
}
