// Why: the windowed runs: a script posts real messages to a real window and
// draws every step through a swapchain, and draw is the interactive session.
//
// What: CmdScript, CmdDraw, Want, the event wait (Drain, Settle), the frame
// step, and the GPU checks (snapshot readback, Hidden while minimised).
//
// How: each script step posts its messages through src/plat, then takes
// events, feeding every one to the App, until the one the step caused
// arrives, within a deadline; so motion is never coalesced and the run is
// the same on any machine. A step's frame resizes the swapchain on a
// Resized event or an Outdated frame.

import std.fs
import std.gpu
import std.sim
import std.time
import std.window
import src.app
import src.doc
import plat
import src.script
import src.screen

// The longest wait for the event a posted message causes.
const WaitMillis: i64 = 5000

// Want is the event a posted step waits for.
enum Want {
    Nothing
    Pointer(x: int, y: int)
    Button(down: bool)
    KeyUp(key: window.Key)
    Text(ch: char)
    Resized
    Minimized
    Restored
    Focus(on: bool)
    Moved(x: int, y: int)
    Close
}

Matches(w: &Want, k: &window.EventKind): bool {
    return match *w {
        .Nothing { true }
        .Pointer(x, y) {
            match *k {
                .Pointer(x: ex, y: ey, id: _) { int(Cast[i64](ex)) == x && int(Cast[i64](ey)) == y }
                _ { false }
            }
        }
        .Button(down) {
            match *k {
                .Button(
                    button,
                    down: ed,
                    x: _,
                    y: _,
                    mods: _,
                    id: _,
                ) { button == .Left && ed == down }
                _ { false }
            }
        }
        .KeyUp(key) {
            match *k {
                .Key(
                    key: ek,
                    layout: _,
                    scancode: _,
                    down,
                    repeat: _,
                    mods: _,
                ) { ek == key && !down }
                _ { false }
            }
        }
        .Text(ch) {
            match *k {
                .Text(ch: ec) { ec == ch }
                _ { false }
            }
        }
        .Resized {
            match *k {
                .Resized(width: _, height: _) { true }
                _ { false }
            }
        }
        .Minimized {
            match *k {
                .Minimized { true }
                _ { false }
            }
        }
        .Restored {
            match *k {
                .Restored { true }
                _ { false }
            }
        }
        .Focus(on) {
            match *k {
                .Focus(on: eo) { eo == on }
                _ { false }
            }
        }
        .Moved(x, y) {
            match *k {
                .Moved(x: ex, y: ey) { ex == x && ey == y }
                _ { false }
            }
        }
        .Close {
            match *k {
                .CloseRequested { true }
                _ { false }
            }
        }
    }
}

// The position a marker message names; no real move reports it.
const MarkerX: int = 7717
const MarkerY: int = 7727

// Settle waits until every message and request queued so far is handled,
// so a size change that follows a step has reached the App.
Settle(
    sys: &System into ap,
    win: mut window.Window,
    s: &window.Surface,
    ap: mut app.App,
    px: mut []u8,
    line: int,
): Fail!void {
    try Posted(plat.PostMarker(s, MarkerX, MarkerY), line)
    try Drain(sys, win, ap, px, .Moved(x: MarkerX, y: MarkerY), line)
}

// Drain feeds every queued event to the App until want arrives, or, for
// Nothing, until the queue is empty.
Drain(
    sys: &System into ap,
    win: mut window.Window,
    ap: mut app.App,
    px: mut []u8,
    want: Want,
    line: int,
): Fail!void {
    if want is .Nothing {
        for ev := win.Poll() {
            try Feed(sys, ap, px, ev.kind)
        }
        return
    }
    // Bound the whole search, including unrelated events. Wait takes no
    // event. This task is the sole reader, so Next consumes the queued
    // event and its borrowed text before the next iteration.
    scope deadline := sys.io.Scope() {
        deadline.CancelAfter(time.Millis(WaitMillis))
        for {
            win.Wait(sys.io) else {
                fail StepFailed(line, msg: "the window did not report the event in time")
            }
            if deadline.Expired() {
                fail StepFailed(line, msg: "the window did not report the event in time")
            }
            ev := win.Next(sys.io) else fail StepFailed(line, msg: "event canceled")
            try Feed(sys, ap, px, ev.kind)
            if Matches(&want, &ev.kind) { return }
        }
    }
}

// Posted fails the step when the OS refused a message.
Posted(ok: bool, line: int): Fail!void {
    if !ok { fail StepFailed(line, msg: "the window refused the message") }
}

// Act posts the messages of st and returns the event to wait for.
Act(
    win: &window.Window,
    s: &window.Surface,
    ap: &app.App,
    st: &script.Step,
    last: mut (x: int, y: int),
    name: str,
): Fail!Want {
    line := st.line
    match st.kind {
        .Move(x, y) {
            c := ap.ToClient(doc.Point(x, y))
            *last = c
            try Posted(plat.PostMove(s, c.x, c.y), line)
            return .Pointer(x: c.x, y: c.y)
        }
        .Down {
            try Posted(plat.PostButton(s, true, last.x, last.y), line)
            return .Button(down: true)
        }
        .Up {
            try Posted(plat.PostButton(s, false, last.x, last.y), line)
            return .Button(down: false)
        }
        .Key(name: k) {
            pal := match k {
                .Palette(index) { index }
                _ { 0 }
            }
            vk := plat.KeyCode(name, pal)
            try Posted(plat.PostKey(s, vk, true), line)
            try Posted(plat.PostKey(s, vk, false), line)
            return .KeyUp(key: KeyOf(k))
        }
        .Resize(width, height) {
            (width: cw, height: ch) := win.Size()
            if cw == width && ch == height { return .Nothing }
            try Posted(plat.ResizeClient(s, width, height), line)
            return .Resized
        }
        .Minimize {
            try Posted(plat.PostSize(s, true, 0, 0), line)
            return .Minimized
        }
        .Restore {
            try Posted(plat.PostSize(s, false, ap.client_w, ap.client_h), line)
            return .Restored
        }
        .Focus(on) {
            try Posted(plat.PostFocus(s, on), line)
            return .Focus(on)
        }
        .Close {
            try Posted(plat.PostClose(s), line)
            return .Close
        }
        .Cursor(name: c) {
            match c {
                .Hidden { win.SetCursorMode(.Hidden) else fail StepFailed(
                    line,
                    msg: "SetCursorMode failed",
                ) }
                _ {
                    win.SetCursorMode(.Normal) else fail StepFailed(
                        line,
                        msg: "SetCursorMode failed",
                    )
                    shape := match c {
                        .Crosshair { window.Cursor.Crosshair }
                        .Hand { .Hand }
                        .Text { .Text }
                        _ { .Arrow }
                    }
                    win.SetCursor(shape) else fail StepFailed(line, msg: "SetCursor failed")
                }
            }
            return .Nothing
        }
        .Fullscreen(on) {
            f := if on { window.Fullscreen.Borderless } else { .Windowed }
            win.SetFullscreen(f) else fail StepFailed(line, msg: "SetFullscreen failed")
            // The window thread applies it later: the runner then settles, so its
            // Resized events reach the App before the next point is mapped.
            return .Nothing
        }
        .ExpectHeld(left) {
            held := win.Held().IsButtonDown(.Left)
            if held != left || ap.held_left != left {
                fail StepFailed(line, msg: "held state differs")
            }
            return .Nothing
        }
        _ { return .Nothing }
    }
}

// KeyName is the plat name of a script key.
KeyName(k: &script.StepKind): str {
    match *k {
        .Key(name) {
            return match name {
                .Undo { "undo" }
                .Redo { "redo" }
                .Clear { "clear" }
                .Bigger { "bigger" }
                .Smaller { "smaller" }
                .Type { "type" }
                .Escape { "escape" }
                .Backspace { "backspace" }
                .Palette(index: _) { "palette" }
            }
        }
        _ { return "" }
    }
}

// Frame draws one frame, resizing the swapchain when the window changed.
Frame(
    sys: &System,
    win: &window.Window,
    v: mut screen.Viewer,
    ap: mut app.App,
    resizes: mut int,
    line: int,
): Fail!screen.Shown {
    if ap.resizes != *resizes && !ap.minimized {
        *resizes = ap.resizes
        (width: w, height: h) := win.Size()
        if w > 0 && h > 0 {
            v.Resize(sys.io, w, h) else e fail GpuFailed(sys, line, e)
        }
    }
    var shown := v.Draw(sys.io) else e fail GpuFailed(sys, line, e)
    if shown == .Outdated {
        (width: w, height: h) := win.Size()
        if w > 0 && h > 0 {
            v.Resize(sys.io, w, h) else e fail GpuFailed(sys, line, e)
            shown = v.Draw(sys.io) else e fail GpuFailed(sys, line, e)
        }
    }
    return shown
}

// GpuFailed turns a GPU error into a step failure naming it; a misuse's
// detail goes to standard error first.
GpuFailed(sys: &System, line: int, e: gpu.Error): StepFailed | OutOfMemory {
    m := match e {
        gpu.Invalid(misuse, at) {
            _ = sys.PrintErr("sketch: GPU misuse: {misuse} (at {at})\n") else {}
            "GPU misuse"
        }
        gpu.NoAdapter { "no matching GPU adapter" }
        gpu.Unsupported { "unsupported on this target" }
        gpu.DeviceLost(reason: _) { "GPU device lost" }
        gpu.SurfaceLost { "window surface lost" }
        gpu.Missing(feature: _) { "missing required GPU feature" }
        OutOfMemory { return OutOfMemory }
        _ { "GPU error" }
    }
    return StepFailed(line, msg: m)
}

// Session is what a windowed run opens; Close ends it in order.
linear struct Session {
    win: window.Window
    surf: window.Surface
    v: screen.Viewer
}

OpenSession(sys: &System, width: int, height: int, o: WinOpts): ?Session {
    var wo := window.DefaultWindowOptions
    wo.title = "sketch"
    wo.width = width
    wo.height = height
    wo.visible = o.visible
    win := window.Open(sys.io, wo) else {
        _ = sys.PrintErr("sketch: cannot open a window\n") else {}
        return none
    }
    surf := win.Surface() else {
        win.Close()
        _ = sys.PrintErr("sketch: cannot open a window\n") else {}
        return none
    }
    vo := screen.ViewOptions(backend: o.backend, software: o.software, debug: o.debug, mode: o.mode)
    if o.discard {
        ok := screen.Discard(sys.heap, sys.io, &win, vo) else { false }
        if !ok {
            _ = sys.PrintErr("sketch: cannot discard the preview frame\n") else {}
            surf.Close()
            win.Close()
            return none
        }
    }
    v := screen.NewViewer(sys.heap, sys.io, &win, width, height, vo) else e {
        msg := match GpuFailed(sys, 0, e) {
            StepFailed(line: _, msg) { msg }
            _ { "out of memory" }
        }
        _ = sys.PrintErr("sketch: {msg}\n") else {}
        surf.Close()
        win.Close()
        return none
    }
    return some(Session(win, surf, v))
}

// CloseSession ends the session and reports leaked device objects.
CloseSession(sys: &System, s: Session): bool {
    var Session(win, surf, v) := s
    leaks := v.Close(sys.io)
    surf.Close()
    win.Close()
    if leaks.native != 0 || leaks.errors != 0 {
        _ = sys.PrintErr("sketch: leaks native={leaks.native} errors={leaks.errors}\n") else {}
        return false
    }
    return true
}

// Show uploads the picture when it changed and draws a frame.
Show(
    sys: &System,
    ses: mut Session,
    ap: mut app.App,
    px: []u8,
    changed: bool,
    resizes: mut int,
    line: int,
): Fail!screen.Shown {
    if changed {
        ses.v.Upload(px) else e fail GpuFailed(sys, line, e)
    }
    return try Frame(sys, &ses.win, mut ses.v, ap, resizes, line)
}

CmdScript(sys: &System, path: str, o: WinOpts): int {
    if !plat.Supported {
        _ = sys.PrintErr("sketch: script: unsupported on this target\n") else {}
        return ExitFail
    }
    sc := LoadScript(sys, path) else return ExitFail
    var ses := OpenSession(sys, sc.width, sc.height, o) else return ExitFail
    status := RunWindowed(sys, mut ses, &sc) else e { Failed(sys, path, e) }
    if !CloseSession(sys, ses) { return ExitFail }
    return status
}

RunWindowed(sys: &System, ses: mut Session, sc: &script.Script): Fail!int {
    var ap := app.NewApp(sys.arena, sc.width, sc.height)
    (width: cw, height: ch) := ses.win.Size()
    ap.client_w = cw
    ap.client_h = ch
    px := try sys.arena.Slice[u8](sc.width * sc.height * 4)
    var resizes := 0
    try Drain(sys, mut ses.win, mut ap, px, .Nothing, 0)
    _ = ap.Sync(px)
    _ = try Show(sys, ses, mut ap, px[..], true, mut resizes, 0)
    var last := (x: 0, y: 0)
    var caption_len := 0
    var clip := Clipboard.New()
    var world := try sim.Sim.New(sys.arena, 1)
    defer world.Free()
    for i in 0..sc.steps.Len() {
        st := &sc.steps[i]
        var changed := false
        if action := ScriptEdit(st) {
            if !try clip.Apply(sys.heap, world.Io(), &ses.win, mut ap.doc, action) {
                fail StepFailed(line: st.line, msg: "private clipboard unavailable")
            }
            caption_len = ap.doc.caption.Len()
            try CaptionTitle(&ses.win, &ap.doc, st.line)
            continue
        }
        typing := ap.typing
        done := try Common(sys, mut ap, px, st)
        if done {
            changed = ap.Sync(px)
        } else {
            want := try Act(&ses.win, &ses.surf, &ap, st, mut last, KeyName(&st.kind))
            try Drain(sys, mut ses.win, mut ap, px, want, st.line)
            changed = true
            match st.kind {
                .Resize(
                    width: _,
                    height: _,
                ) | .Fullscreen(on: _) { try Settle(
                    sys,
                    mut ses.win,
                    &ses.surf,
                    mut ap,
                    px,
                    st.line,
                ) }
                _ {}
            }
            if st.kind is .Text(s) {
                // Each character is a message of its own.
                for c in s.Scalars() {
                    try Posted(plat.PostChar(&ses.surf, c), st.line)
                    try Drain(sys, mut ses.win, mut ap, px, .Text(ch: c), st.line)
                }
            }
        }
        if ap.closing { break }
        if ap.typing && !typing { Anchor(&ses.win, sys.io) }
        if ap.doc.caption.Len() != caption_len {
            caption_len = ap.doc.caption.Len()
            try CaptionTitle(&ses.win, &ap.doc, st.line)
        }
        shown := try Show(sys, ses, mut ap, px[..], changed, mut resizes, st.line)
        match st.kind {
            .Minimize {
                if shown != .Hidden {
                    fail StepFailed(line: st.line, msg: "a minimised window's frame was not Hidden")
                }
            }
            .Snapshot(path: _) {
                got := ses.v.Readback(sys.arena, sys.io) else e fail GpuFailed(sys, st.line, e)
                if got.Len() != px.Len() {
                    fail StepFailed(line: st.line, msg: "the GPU readback has the wrong size")
                }
                for k in 0..px.Len() {
                    if got[k] != px[k] {
                        _ = sys.PrintErr("sketch: the readback differs at byte {k}\n") else {}
                        fail StepFailed(
                            line: st.line,
                            msg: "the GPU readback differs from the canvas",
                        )
                    }
                }
            }
            _ {}
        }
    }
    return ExitOk
}

CmdDraw(sys: &System, file: str, o: WinOpts): int {
    var d := doc.NewDoc(sys.arena, 640, 480)
    if file.Len() > 0, text := ReadIfPresent(sys, file) {
        d = doc.Load(sys.arena, text) else {
            _ = sys.PrintErr("sketch: {file}: not a sketch file\n") else {}
            return ExitFail
        }
    }
    var wo := o
    wo.visible = true
    var ses := OpenSession(sys, d.width, d.height, wo) else return ExitFail
    var ap := app.NewApp(sys.arena, d.width, d.height)
    ap.doc = d
    status := Interact(sys, mut ses, mut ap, file) else e { Failed(sys, file, e) }
    if !CloseSession(sys, ses) { return ExitFail }
    return status
}

ReadIfPresent(sys: &System, file: str): ?str from sys.arena {
    text := fs.ReadText(sys.arena, sys.io, file) else return none
    return some(text)
}

Interact(sys: &System into ap, ses: mut Session, ap: mut app.App, file: str): Fail!int {
    px := try sys.arena.Slice[u8](ap.doc.width * ap.doc.height * 4)
    (width: cw, height: ch) := ses.win.Size()
    ap.client_w = cw
    ap.client_h = ch
    var resizes := 0
    _ = ap.Sync(px)
    _ = try Show(sys, ses, ap, px[..], true, mut resizes, 0)
    ses.win.SetCursor(.Crosshair) else {}
    var clip := Clipboard.New()
    try CaptionTitle(&ses.win, &ap.doc, 0)
    for !ap.closing {
        ses.win.Wait(sys.io) else break
        for ev := ses.win.Poll() {
            before := ap.doc.caption.Len()
            typing := ap.typing
            action := Shortcut(&ev.kind)
            try Feed(sys, ap, px, ev.kind)
            if ap.closing { break }
            if ap.typing && !typing { Anchor(&ses.win, sys.io) }
            if ap.typing, edit := action {
                if !try clip.Apply(sys.heap, sys.io, &ses.win, mut ap.doc, edit) {
                    sys.PrintErr("sketch: clipboard busy or unavailable\n") else {}
                }
            }
            if ap.doc.caption.Len() != before { try CaptionTitle(&ses.win, &ap.doc, 0) }
        }
        // Draw once the queue is empty, so a burst of motion is one frame.
        if !ap.closing {
            _ = try Show(sys, ses, ap, px[..], true, mut resizes, 0)
        }
    }
    if file.Len() > 0 {
        text := try doc.Save(sys.arena, &ap.doc)
        fs.WriteAll(sys.io, file, text) else fail StepFailed(line: 0, msg: "cannot save the file")
    }
    return ExitOk
}
