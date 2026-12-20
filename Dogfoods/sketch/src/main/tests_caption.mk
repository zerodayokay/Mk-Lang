// Why: the paint program must remain usable without a real clipboard,
// touch screen or IME, even on a high-DPI monitor.
// What: cancellation, final contact positions, shortcuts and the byte cap.
// How: feed events directly into the same application the viewer uses.
// No test reads the system clipboard or opens a visible window.

import src.app
import src.doc
import std.window

test "headless sketch contact end includes the last point and ignores unrelated contacts" (sys: &System) {
    var ap := app.NewApp(sys.arena, 32, 32)
    ap.doc.SetRadius(1)
    var px: [32 * 32 * 4]u8 = Zero()
    try Feed(
        sys,
        mut ap,
        mut px,
        window.EventKind.Touch(phase: window.TouchPhase.Begin, x: 2.0, y: 2.0, id: 8),
    )
    try Feed(
        sys,
        mut ap,
        mut px,
        window.EventKind.Touch(phase: window.TouchPhase.Cancel, x: 2.0, y: 2.0, id: 7),
    )
    Assert(ap.touch.Must() == 8)
    try Feed(
        sys,
        mut ap,
        mut px,
        window.EventKind.Touch(phase: window.TouchPhase.End, x: 23.0, y: 2.0, id: 8),
    )
    Assert(ap.touch.IsNone() && ap.doc.Counts().strokes == 1)
    for x in 2..24 { Assert(px[(2 * 32 + x) * 4] == 0) }
    try Feed(
        sys,
        mut ap,
        mut px,
        window.EventKind.Touch(phase: window.TouchPhase.Begin, x: 4.0, y: 20.0, id: 10),
    )
    try Feed(sys, mut ap, mut px, window.EventKind.Focus(on: false))
    Assert(ap.touch.IsNone() && ap.doc.Counts().strokes == 1)
    Assert(px[(20 * 32 + 4) * 4] == 255)
}

test "headless sketch copies whole captions and pastes one line on a scalar boundary" (sys: &System) {
    var d := doc.NewDoc(sys.arena, 32, 32)
    var clip := Clipboard.New()
    try clip.Local(mut d, Edit.Paste)
    try PasteText(mut d, "a\tbé\r\nnext")
    Assert(d.CaptionText() == "abé")
    try clip.Local(mut d, Edit.Copy)
    d.Backspace()
    try clip.Local(mut d, Edit.Paste)
    Assert(d.CaptionText() == "ababé")
    for d.caption.Len() < doc.MaxCaption - 1 { try d.Type('x') }
    try PasteText(mut d, "é")
    Assert(d.caption.Len() == doc.MaxCaption - 1)
    try PasteText(mut d, "y")
    Assert(d.caption.Len() == doc.MaxCaption)
}

test "headless sketch shortcuts require a deliberate chord and scale the IME caret" {
    var mods := NoMods
    for key in [window.Key.KeyC, window.Key.KeyV] {
        mods.ctrl = false
        for down in [false, true] {
            for repeat in [false, true] {
                for ctrl in [false, true] {
                    mods.ctrl = ctrl
                    k := window.EventKind.Key(key, layout: key, scancode: 0, down, repeat, mods)
                    Assert(Shortcut(&k).IsSome() == (down && !repeat && ctrl))
                }
            }
        }
    }
    Assert(ImeHeight(&window.MonitorInfo(dpi: 96, ..zero)) == 18)
    Assert(ImeHeight(&window.MonitorInfo(dpi: 144, ..zero)) == 27)
    Assert(ImeHeight(&window.MonitorInfo(dpi: 0, ..zero)) == 18)
}
