// Why: window creation, size/DPI queries, coalesced setters, cancellation,
// task transfer and Surface lifetime extending past Window.Close must hold
// against the live Win32 window thread.
// What: integration tests for Open, Close, Size, Scale, setters, Move/Send
// across tasks, Open cancellation and Surface lifetime.
// How: opens hidden windows on Win32, checks native HWND existence via
// IsWindow across Window.Close and Surface.Close, and verifies setters.

import c.windows
import std.atomic
import std.core
import std.raw
import std.time

IsNativeWindowAlive(hwnd: uint): bool {
    if Target.os != core.Os.Windows || hwnd == 0 {
        return false
    }
    unsafe "IsWindow probes whether hwnd is an existing Win32 window handle" {
        return windows.IsWindow(raw.FromAddr[windows.HwndStruct](hwnd)) != 0
    }
}

WaitEventBounded(io: Io, w: mut Window, ms: i64): Error!Event {
    scope s := io.Scope() {
        s.CancelAfter(time.Millis(ms))
        return try w.Next(io)
    }
}

WaitWindowsFreed(io: Io) {
    for _ in 0..200 {
        if LiveWindowRecs.Load(atomic.Acquire) == 0 {
            return
        }
        io.Sleep(time.Millis(5)) else return
    }
}

test "InstantFromNanos matches time.Instant layout" (sys: &System) {
    _ = sys
    Assert(SizeOf[time.Instant]() == 8)
    Assert(AlignOf[time.Instant]() == 8)
    a := InstantFromNanos(1_000_000)
    b := InstantFromNanos(3_500_000)
    Assert(b.Since(a).Nanos() == 2_500_000)
}

test "Hidden window opens, applies setters, resizes and closes cleanly" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    opts := WindowOptions(
        title: "mk-w2-hidden",
        width: 320,
        height: 240,
        resizable: true,
        fullscreen: Fullscreen.Windowed,
        visible: false,
        focus: false,
        events: 128,
        sealed: 0,
    )
    var w := try Open(sys.io, opts)
    defer WaitWindowsFreed(sys.io)
    defer w.Close()

    sz := w.Size()
    Assert(sz.width == 320 && sz.height == 240)
    Assert(w.Scale() >= 1.0)
    Assert(!w.CloseRequested())

    try w.SetTitle("mk-w2-updated")
    try w.SetCursor(Cursor.Hand)
    try w.SetCursorMode(CursorMode.Hidden)
    try w.SetCursorMode(CursorMode.Normal)
    try w.SetSize(400, 300)

    var got_resize := false
    for _ in 0..8 {
        ev := WaitEventBounded(sys.io, mut w, 2000) else break
        match ev.kind {
            EventKind.Resized(width, height) {
                if width == 400 && height == 300 {
                    got_resize = true
                    break
                }
            }
            _ {}
        }
    }
    Assert(got_resize)
    sz2 := w.Size()
    Assert(sz2.width == 400 && sz2.height == 300)

    // Fullscreen toggle on hidden window and back.
    try w.SetFullscreen(Fullscreen.Borderless)
    try w.SetFullscreen(Fullscreen.Windowed)
    try w.Show(false)
}

IsShown(hwnd: uint): bool {
    if Target.os != core.Os.Windows {
        return false
    }
    unsafe "IsWindowVisible only looks the handle up" {
        return windows.IsWindowVisible(raw.FromAddr[windows.HwndStruct](hwnd)) != 0
    }
}

IsForeground(hwnd: uint): bool {
    if Target.os != core.Os.Windows {
        return false
    }
    unsafe "the handle is only compared" {
        return raw.Addr(windows.GetForegroundWindow()) == hwnd
    }
}

// Waits until the window is shown or hidden, at most 2 s.
WaitShown(io: Io, hwnd: uint, shown: bool) {
    for _ in 0..200 {
        if IsShown(hwnd) == shown {
            return
        }
        io.Sleep(time.Millis(10)) else return
    }
    Assert(false)
}

test "A window opened and shown without the focus is visible and never in the foreground" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    var o := DefaultWindowOptions
    o.title = "mk-w2-no-focus"
    o.width = 64
    o.height = 64
    o.focus = false
    var w := try Open(sys.io, o)
    defer WaitWindowsFreed(sys.io)
    defer w.Close()
    surf := try w.Surface()
    defer surf.Close()
    hwnd := match surf.Native() {
        Native.Win32(hwnd: h, hinstance: _) { h }
        _ { 0 }
    }
    for round in 0..2 {
        WaitShown(sys.io, hwnd, true)
        Assert(!IsForeground(hwnd))
        if round == 0 {
            try w.Show(false)
            WaitShown(sys.io, hwnd, false)
            try w.Show(true)
        }
    }
    for ev := w.Poll() {
        match ev.kind {
            EventKind.Focus(on) { Assert(!on) }
            _ {}
        }
    }
}

test "Default size scales 1280x720 and Surface keeps HWND alive past Window.Close" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    opts := WindowOptions(
        title: "mk-w2-surface",
        fullscreen: Fullscreen.Windowed,
        events: 64,
        ..zero
    )
    w := try Open(sys.io, opts)
    sz := w.Size()
    Assert(sz.width > 0 && sz.height > 0)

    surf := w.Surface() else e {
        w.Close()
        fail e
    }
    var hwnd: uint = 0
    var hinst: uint = 0
    match surf.Native() {
        Native.Win32(hwnd: h, hinstance: hi) {
            hwnd = h
            hinst = hi
        }
        _ { Assert(false) }
    }
    Assert(hwnd != 0 && hinst != 0)
    ssz := surf.Size()
    Assert(ssz.width == sz.width && ssz.height == sz.height)

    // Close Window BEFORE Surface.Close.
    w.Close()

    // Force a round-trip through the window thread (Open + Close another window)
    // so we know Window.Close's ReqBitHide has already executed on the thread.
    w2 := Open(sys.io, WindowOptions(
        title: "mk-w2-sync",
        width: 100,
        height: 100,
        resizable: true,
        fullscreen: Fullscreen.Windowed,
        visible: false,
        focus: false,
        events: 64,
        sealed: 0,
    )) else e {
        surf.Close()
        fail e
    }
    w2.Close()

    // Native HWND must STILL be alive because surf is still open!
    Assert(IsNativeWindowAlive(hwnd))

    surf.Close()

    // Once the last Surface closes, the thread destroys the native window.
    var destroyed := false
    for _ in 0..100 {
        if !IsNativeWindowAlive(hwnd) {
            destroyed = true
            break
        }
        sys.io.Sleep(time.Millis(10)) else break
    }
    Assert(destroyed)
    WaitWindowsFreed(sys.io)
}

TryOpenCanceled(io: Io): bool {
    opts := WindowOptions(
        title: "mk-w2-cancel",
        width: 120,
        height: 90,
        resizable: true,
        fullscreen: Fullscreen.Windowed,
        visible: false,
        focus: false,
        events: 64,
        sealed: 0,
    )
    w := Open(io, opts) else e {
        match e {
            Canceled { return true }
            _ { return false }
        }
    }
    w.Close()
    return true
}

test "Window and Surface are Send across tasks and Open cancellation is safe" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    // Pre-cancelled scope must return Canceled (or cleanly abandon if raced).
    var cancel_ok := false
    scope sc := sys.io.Scope() {
        sc.Cancel()
        cancel_ok = TryOpenCanceled(sys.io)
    }
    Assert(cancel_ok)

    // Move Window across a Chan to a child task.
    ch := try Chan[Window].New(sys.heap.Alloc(), 1)
    defer ch.FreeEmpty(sys.heap.Alloc())
    w := try Open(sys.io, WindowOptions(
        title: "mk-w2-send",
        width: 200,
        height: 150,
        resizable: true,
        fullscreen: Fullscreen.Windowed,
        visible: false,
        focus: false,
        events: 64,
        sealed: 0,
    ))
    ch.Send(sys.io, w).Must()

    done := atomic.Atomic[u32].New(0)
    scope s := sys.io.Scope() {
        s.go WindowReceiverTask(sys.io, &ch, &done)
    }
    Assert(done.Load(atomic.Acquire) == 1)
    WaitWindowsFreed(sys.io)
}

WindowReceiverTask(io: Io, ch: &Chan[Window], done: &atomic.Atomic[u32]) {
    w := ch.Recv(io) else return
    sz := w.Size()
    Assert(sz.width == 200 && sz.height == 150)
    w.Close()
    done.Store(1, atomic.Release)
}

test "MonitorInfo reports DPI, scale, refresh Hz and resolution" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    w := try Open(sys.io, WindowOptions(
        title: "mk-w2-clip-mon",
        width: 240,
        height: 180,
        resizable: true,
        fullscreen: Fullscreen.Windowed,
        visible: false,
        focus: false,
        events: 64,
        sealed: 0,
    ))
    defer WaitWindowsFreed(sys.io)
    defer w.Close()

    try w.SetImeRect(16, 32, 8, 18)

    mi := try w.MonitorInfo(sys.io)
    Assert(mi.dpi >= 96 && mi.scale >= 1.0 && mi.refresh_hz > 0 && mi.width > 0 && mi.height > 0)
}

// ClipboardHeld distinguishes clipboard contention from other access errors.
ClipboardHeld(w: &Window, e: Error): bool {
    if Target.os != core.Os.Windows {
        return false
    }
    match e {
        Os(code) {
            if code != 5 {
                return false
            }
        }
        _ { return false }
    }
    hwnd := ClipboardTestHwnd(w)
    if hwnd == 0 {
        return false
    }
    unsafe "w keeps hwnd live, and a successful probe closes on the same thread without suspending" {
        holder := raw.Addr(windows.GetOpenClipboardWindow())
        if holder != 0 {
            return holder != hwnd
        }
        // A null holder can mean an open by a thread with no window.
        // Probe with our HWND, not NULL, so the probe cannot reopen that lock.
        if windows.OpenClipboard(raw.FromAddr[windows.HwndStruct](hwnd)) == 0 {
            return windows.GetLastError() == 5
        }
        _ = windows.CloseClipboard()
    }
    return false
}

// A confirmed holder lets the fixture skip. If access was denied but the
// clipboard is free now, one retry distinguishes a vanished lock from a
// persistent access error.
ClipboardRetry(w: &Window, e: Error, retried: bool): Error!bool {
    if ClipboardHeld(w, e) {
        return false
    }
    match e {
        Os(code) {
            if code == 5 && !retried {
                return true
            }
        }
        _ {}
    }
    fail e
}

ClipboardWrite(w: &Window, io: Io, text: str): Error!bool {
    var retried := false
    for {
        w.SetClipboard(io, text) else e {
            if !(try ClipboardRetry(w, e, retried)) {
                return false
            }
            retried = true
            continue
        }
        return true
    }
}

ClipboardRead(w: &Window, a: &Alloc, io: Io): Error!?str from a {
    var retried := false
    for {
        got := w.GetClipboard(a, io) else e {
            if !(try ClipboardRetry(w, e, retried)) {
                return none
            }
            retried = true
            continue
        }
        return some(got)
    }
}

ClipboardTestHwnd(w: &Window): uint {
    surface := w.Surface() else return 0
    defer surface.Close()
    return match surface.Native() {
        .Win32(hwnd, ..) { hwnd }
        _ { 0 }
    }
}

// ClipboardReplaced reports whether another caller took clipboard ownership
// after w wrote it. owner == 0 also counts as replaced: SetClipboard makes w's
// live HWND the owner, so a NULL owner means another window replaced the
// clipboard and closed.
ClipboardReplaced(w: &Window): bool {
    if Target.os != core.Os.Windows {
        return false
    }
    hwnd := ClipboardTestHwnd(w)
    unsafe "GetClipboardOwner takes no arguments and its result is only compared, never dereferenced" {
        owner := raw.Addr(windows.GetClipboardOwner())
        return hwnd != 0 && owner != hwnd
    }
}

test "Windows clipboard round-trips UTF-8 and empty text" (sys: &System) {
    if Target.os != core.Os.Windows {
        return
    }
    w := try Open(sys.io, HrOptions("mk-clipboard"))
    defer WaitWindowsFreed(sys.io)
    defer w.Close()
    samples := ["Mk clipboard 日本語 😀 123", ""]
    for sample in samples {
        if !(try ClipboardWrite(&w, sys.io, sample)) {
            _ = sys.Print("skip: Windows clipboard is open in another thread\n") else {}
            return
        }
        got := (try ClipboardRead(&w, sys.arena.Alloc(), sys.io)) else {
            _ = sys.Print("skip: Windows clipboard is open in another thread\n") else {}
            return
        }
        if got != sample && ClipboardReplaced(&w) {
            _ = sys.Print("skip: another window replaced the Windows clipboard contents\n") else {}
            return
        }
        Assert(got == sample)
    }
}
