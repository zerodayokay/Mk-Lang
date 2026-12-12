// Why: the scripted input path must hit exactly the same pixel as a
// direct canvas event, including the right and bottom edges after resize.
// What: coordinate round trips and focus loss during a brush stroke.
// How: synthesize std.window events and compare the incremental RGBA
// canvas with a full repaint, without a window system or a device.

import std.image
import std.window
import src.app
import src.doc

test "headless sketch maps every canvas pixel at fractional scales" (sys: &System) {
    for side in [16, 17, 63, 128, 255, 2047] {
        var ap := app.NewApp(sys.arena, side, side)
        for w in [side, side + 1, side + side / 3, 2 * side - 1, 2 * side] {
            h := w + 1
            ap.Apply(sys.arena, window.EventKind.Resized(width: w, height: h)).Must()
            for i in 0..side {
                j := side - i - 1
                client := ap.ToClient(doc.Point(x: i, y: j))
                Assert(client.x >= 0 && client.x < w && client.y >= 0 && client.y < h)
                p := ap.ToCanvas(Cast[f32](client.x), Cast[f32](client.y))
                Assert(p.x == i && p.y == j)
            }
        }
        Assert(ap.resizes == 5)
    }
}

test "headless sketch focus loss repaints the clipped edge of a partial stroke" (sys: &System) {
    var ap := app.NewApp(sys.arena, 16, 17)
    var live: [16 * 17 * 4]u8 = [0; 16 * 17 * 4]
    var fresh: [16 * 17 * 4]u8 = [0; 16 * 17 * 4]
    Assert(ap.Sync(mut live))
    ap.doc.SetRadius(1)
    Feed(sys, mut ap, mut live, window.EventKind.Button(button: window.Button.Left, down: true, x: 15.0, y: 16.0, mods: NoMods, id: 0)).Must()
    Assert(ap.held_left)
    // A radius-one disc in a corner covers the corner and its two
    // orthogonal neighbours. Its alpha is opaque on the whole canvas.
    var painted := 0
    for i in 0..16 * 17 {
        Assert(live[i * 4 + 3] == 255)
        if live[i * 4] == 0 {
            painted += 1
            Assert(i == 271 || i == 270 || i == 255)
        }
    }
    Assert(painted == 3)
    Feed(sys, mut ap, mut live, window.EventKind.Pointer(x: 0.0, y: 0.0, id: 0)).Must()
    Feed(sys, mut ap, mut live, window.EventKind.Focus(on: false)).Must()
    Assert(!ap.held_left && ap.doc.Counts().strokes == 0)
    Assert(!ap.Sync(mut live))
    doc.Paint(&ap.doc, mut fresh)
    from_events := image.Image(width: 16, height: 17, pixels: image.Pixels.Rgba8, data: &live)
    from_doc := image.Image(width: 16, height: 17, pixels: image.Pixels.Rgba8, data: &fresh)
    diff := image.Compare(&from_events, &from_doc, 0).Must()
    Assert(diff.max == 0 && diff.pixels == 272)
}
