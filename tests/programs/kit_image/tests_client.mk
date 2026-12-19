// Why: advancing a reader must preserve any explicitly retained display.
// What: a public caller for FrameReader, Clone and Current.
// How: decode a two-color GIF under an allocator limit, then compare
// a snapshot of the first frame with the final borrowed display.

import image
import std.mem
import pixels = std.image

test "Image client keeps one display while the decoder advances" (sys: &System) {
    var bytes := List[u8].New(sys.arena)
    try bytes.Extend(b"GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xFF\x00\x00")
    try bytes.Extend(b",\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x4C\x01\x00")
    try bytes.Extend(b",\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02\x44\x01\x00;")
    gif := bytes.Done()
    budget := mem.Limit.New(sys.heap.Alloc(), 1024 * 1024)
    var work := try Arena.NewIn(budget.Alloc())
    defer work.Free()
    var reader := try image.FrameReader.New(&work, gif[..], image.DefaultLimits)
    first := (try reader.Next()).Must()
    keep := try first.Clone(sys.arena)
    last := (try reader.Next()).Must()
    Assert(keep.image.data[0] == 255 && last.image.data[0] == 0)
    Assert((try pixels.Compare(&keep.image, &last.image, 0)).over == 1)
    Assert((try reader.Next()).IsNone())
    Assert(reader.Current().Must().image.data[0] == 0)
}
