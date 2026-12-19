// Why: rendering another platform's policy may fail under an arena cap.
// What: repeatable previews after each transient and persistent refusal.
// How: keep the original profile in a separate arena, release the preview
// storage and compare the retry with a known complete rendering.

import std.mem
import std.testing

test "Sandbox preview stays reusable after allocation failure" (sys: &System) {
    a := sys.arena
    var profile := NewSeatbeltProfile(a)
    for i in 0..32 {
        path := try a.Fmt("/tmp/receipts/{i}", (i))
        try profile.AllowReadPath(a, path)
    }
    expected := try profile.RenderSbpl(a)
    for persistent in [false, true] {
        result := try testing.CheckAllocations(sys.heap.Alloc(), 1, 64, persistent, fn(
            f: &mem.Failing,
            at: int,
        ) {
            var scratch := Arena.NewIn(f.Alloc()).Must()
            match MacArm.PreviewSeatbelt(&scratch, &profile) {
                ok(output) { Assert(output == expected && f.Failed() == 0) }
                err(OutOfMemory) { Assert(f.Failed() > 0) }
                _ { Assert(false) }
            }
            scratch.Free()
            Assert(MacArm.PreviewSeatbelt(a, &profile).Must() == expected)
        })
        Assert(result.points > 0)
        try sys.Print("preview refusals={n} persistent={persistent} peak={peak}\n",
            (n: result.points, persistent, peak: result.peak))
    }
}
