// Why: rendering another platform's policy may fail under an arena cap.
// What: repeatable previews after each transient and persistent refusal.
// How: keep the original profile in a separate arena, release the preview
// storage and compare the retry with a known complete rendering.

import std.mem

test "Sandbox preview stays reusable after allocation failure" (sys: &System) {
    a := sys.arena
    var profile := NewSeatbeltProfile(a)
    for i in 0..32 {
        path := try a.Fmt("/tmp/receipts/{i}", (i))
        try profile.AllowReadPath(a, path)
    }
    expected := try profile.RenderSbpl(a)
    for persistent in [false, true] {
        var reached := false
        for at in 1..64 {
            counted := mem.Counting.New(sys.heap.Alloc())
            failer := if persistent { mem.Failing.NewFrom(counted.Alloc(), at) } else {
                mem.Failing.New(counted.Alloc(), at)
            }
            var scratch := try Arena.NewIn(failer.Alloc())
            match MacArm.PreviewSeatbelt(&scratch, &profile) {
                ok(result) {
                    Assert(result == expected && failer.Failed() == 0)
                    reached = true
                }
                err(e) { match e {
                    OutOfMemory { Assert(failer.Failed() > 0) }
                    _ { Assert(false) }
                } }
            }
            scratch.Free()
            Assert(counted.Bytes() == 0 && counted.Live() == 0)
            Assert((try MacArm.PreviewSeatbelt(a, &profile)) == expected)
            if reached {
                Assert(at > 1)
                try sys.Print("preview refusals={n} persistent={persistent} peak={peak}\n",
                    (n: at - 1, persistent, peak: counted.Peak()))
                break
            }
        }
        Assert(reached)
    }
}
