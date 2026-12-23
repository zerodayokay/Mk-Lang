// Why: a bad command must fail before opening a window or writing binary data.
// What: validate dimensions, phase, frame count and backend selection.
// How: exercise the same parser used by the executable without requiring a GPU.

import std.gpu

test "live, still and stream parameters" {
    tmp := ["genesis"]
    live := Parse(&tmp) else { Panic("expected the live viewer") }
    Assert(live.frames == 0)
    tmp1 := [
        "genesis",
        "still",
        "planet.png",
        "3840",
        "1000",
        "d3d12",
    ]
    still := Parse(&tmp1) else { Panic("expected a still") }
    Assert(still.height == 2160 && still.phase == 1.0 && still.backend == gpu.Backend.D3d12)
    tmp2 := ["genesis", "stream", "-", "2560", "1080"]
    clip := Parse(&tmp2) else { Panic("expected a stream") }
    Assert(clip.height == 1440 && clip.frames == 1080)
    if bad := Parse(&["genesis", "stream", "-", "1920", "1"]) { _ = bad
        Panic("a clip needs two frames") }
    if bad := Parse(&["genesis", "still", "-", "1920", "250"]) { _ = bad
        Panic("stills need a file") }
    if bad := Parse(&["genesis", "still", "planet.png", "4097", "1000"]) { _ = bad
        Panic("oversized frame") }
    if bad := Parse(&["genesis", "live", "unknown"]) { _ = bad
        Panic("unsupported backend") }
}
